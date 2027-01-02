# Sources:
#   https://github.com/pingdotgg/t3code/pull/37390
#   https://github.com/pingdotgg/t3code/pull/37395
#   https://github.com/pingdotgg/t3code/pull/23753
#   https://github.com/pingdotgg/t3code/pull/29285
#   https://github.com/pingdotgg/t3code/pull/18603
#   https://github.com/pingdotgg/t3code/pull/22075
#   https://github.com/pingdotgg/t3code/pull/20747
#   https://github.com/pingdotgg/t3code/pull/29000
#   https://github.com/pingdotgg/t3code/pull/28378
#   https://github.com/pingdotgg/t3code/pull/28326
#   docs/orchestration-v2/thread-lineage-and-context-transfer.md
#   docs/orchestration-v2/feature-lifecycles.md (fork, merge back, provider switch)
#   docs/internals/context-handoffs.md
#   apps/web/src/components/chat/ThreadRelationshipsControl.tsx (Previous agents, Show more, Disconnect agent session)
#   packages/client-runtime/src/state/threadRelationships.ts (relatives, their order)
#   packages/client-runtime/src/state/threadWorkflows.ts (the turn that can be merged back, a live agent session)
#   apps/web/src/components/ChatView.tsx (Fork from this response)
#   apps/mobile/src/features/threads/ThreadFeed.tsx (Fork from this response, fork not yet received), threadForkNavigation.ts
#   packages/contracts/src/orchestrationV2.ts (thread.fork, thread.merge_back, provider.switch, thread.provider-switched, context-transfer.created, context-transfer.updated, context-handoff.updated)
#   apps/server-ex/lib/hal_c2/orchestration/fork.ex
#   apps/server-ex/lib/hal_c2/orchestration/handoff.ex
#   https://github.com/pingdotgg/t3code/pull/27436

Feature: Forking threads and merging work back
  A fork is a new thread that starts from a finished point in another thread's history.
  Work done in a fork can be merged back into the thread it came from.

  Background:
    Given a connected environment with the thread "Plan billing" whose last agent run finished

  @mc
  Scenario: Forking from the latest finished point
    When a client forks "Plan billing"
    Then a new thread "Plan billing fork" exists
    And it holds the history of "Plan billing" up to its last finished run

  @mc
  Scenario: Forking from a chosen run
    Given "Plan billing" has three finished runs
    When a client forks "Plan billing" at its second run with the title "Try Stripe"
    Then the thread "Try Stripe" holds the history through the second run only

  @mc
  Scenario: A run that has not finished cannot be forked
    Given the agent is still working in "Plan billing"
    When a client forks "Plan billing" at the running run
    Then the fork is rejected because only finished runs can be used

  @mc
  Scenario: A thread with nothing finished cannot be forked
    Given the thread "Empty" has no finished runs
    When a client forks "Empty"
    Then the fork is rejected with "No stable source run was found."

  @mc
  Scenario: A fork does not start an agent until it is used
    When a client forks "Plan billing"
    Then no agent session is started for the fork
    And the fork's context is carried over when its first message is sent

  # Upstream #28378: a fork copied its source's pin, its place in Active, its auto-settle opt-out,
  # its last snooze wake and the thread that delegated it.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A fork starts like a new thread, whatever its source's place and settings
    Given "Plan billing" is pinned, never auto-settles and was started as another thread's subagent
    When a client forks "Plan billing"
    Then the fork is not pinned and is at the top of Active
    And the fork settles on its own like any new thread
    And the fork is not listed as a subagent of any thread

  @mc
  Scenario: A fork on the same agent continues the agent's own conversation
    Given "Plan billing" ran on Codex
    When the user sends the first message in a fork of "Plan billing" on Codex
    Then the agent continues from its own copy of the conversation

  @mc
  Scenario: A fork on another agent receives a written account of the history
    Given "Plan billing" ran on Codex
    When the user sends the first message in a fork of "Plan billing" on Claude
    Then Claude receives a transcript of the history ahead of the message

  @mc
  Scenario: A long history cuts the request that does not fit in its middle
    Given "Plan billing" has more history than fits in a handoff
    When the user sends the first message in a fork on another agent
    Then the first request and the newest work are kept whole
    And the request that does not fit is cut in its middle where it says so

  @mc
  Scenario: A fork outlives the thread it came from
    Given "Try Stripe" is a fork of "Plan billing"
    When "Plan billing" is deleted
    Then "Try Stripe" still holds its history

  @mc
  Scenario: A fork keeps the files its messages carry when the thread it came from is deleted
    Given the first message of "Plan billing" has the file "notes.txt" attached
    And "Try Stripe" is a fork of "Plan billing"
    When "Plan billing" is deleted
    Then "notes.txt" in "Try Stripe" still holds what was attached
    And "notes.txt" still opens from the timeline of "Try Stripe"

  @mc
  Scenario: A fork whose files cannot be copied is refused
    Given the first message of "Plan billing" has the file "notes.txt" attached
    And the disk takes no more files
    When a client forks "Plan billing"
    Then the fork is rejected because the files its messages carry could not be copied
    And no copy of "notes.txt" is left behind

  @mc
  Scenario: Merging a fork back
    Given "Try Stripe" is a fork of "Plan billing" with a finished run
    When a client merges "Try Stripe" back into "Plan billing"
    Then the next message in "Plan billing" carries a summary of the work done in "Try Stripe"

  @mc
  Scenario: Only a fork can be merged back into its parent
    Given "Other work" was not forked from "Plan billing"
    When a client merges "Other work" back into "Plan billing"
    Then the merge is rejected because "Other work" is not a fork of "Plan billing"

  # Upstream #37395: merging back was greyed out on a new fork and its reason could never be seen.
  @backlog @desktop @priority-low
  Scenario: A fork that has not run yet says why it cannot be merged back
    Given "Try Stripe" is a fork of "Plan billing" and no turn has finished in it
    When the user points at merging "Try Stripe" back
    Then the user reads that a turn has to finish in the fork before it can be merged back
    And choosing it does nothing

  @mc
  Scenario: A newer merge replaces one that has not been delivered
    Given "Try Stripe" was merged back into "Plan billing" but no message has been sent since
    When "Try Stripe" is merged back again after more work
    Then only the newer merge is carried with the next message

  @mc
  Scenario: Switching agents mid-thread carries the conversation
    Given "Plan billing" ran on Codex
    When the user switches "Plan billing" to Claude and sends a message
    Then Claude receives the conversation so far ahead of the message

  @mc
  Scenario: Returning to an earlier agent only bridges what it missed
    Given "Plan billing" ran on Codex and then on Claude
    When the user switches "Plan billing" back to Codex and sends a message
    Then Codex resumes its own conversation
    And receives only what happened while Claude was working

  @desktop @mobile @backlog-mobile @priority-high
  Scenario: Forking from a response in the conversation
    When the user forks "Plan billing" from the agent's latest response
    Then "Plan billing fork" opens

  @desktop @mobile @backlog-mobile
  Scenario: A failed fork is reported
    Given the environment rejects the fork
    When the user forks "Plan billing" from a response
    Then the user is told "Failed to fork this response."

  # Upstream #37390: on the phone a fork the environment never answered ended without a word.
  @backlog @mobile
  Scenario: A fork the phone cannot confirm says so
    Given the phone cannot reach the environment of "Plan billing"
    When the user forks "Plan billing" from a response
    Then the user is told the fork could not be confirmed
    And is told to reconnect and check the thread list before trying again

  @backlog @mobile
  Scenario Outline: A response offers forking only when it can be forked
    Given the agent's response <situation>
    When the user looks at the response
    Then forking from it <offered>

    Examples:
      | situation                                  | offered     |
      | belongs to a run and its agent can fork it | is offered  |
      | belongs to an agent that cannot fork       | is not offered |
      | does not belong to a run                   | is not offered |

  @desktop @mobile @backlog-mobile
  Scenario: A fork that has not reached this client yet
    Given the fork was created but its thread has not reached this client
    When the user forks "Plan billing" from a response
    Then the user is told to reconnect and open the fork from the thread list

  @desktop @mobile @backlog-mobile
  Scenario: Seeing a thread's relatives
    Given "Try Stripe" and "Try Paddle" are forks of "Plan billing"
    When the user looks at the relatives of "Plan billing"
    Then both forks are listed with how many are running

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: Finished subagents fold under Previous agents with a failed count
    Given "Plan billing" has 8 finished subagents, 2 of which failed
    When the user looks at its relatives
    Then they are folded under "Previous agents (8)" marked "2 failed"
    And only the first 6 rows are shown, with "Show more" for the rest

  @desktop @mobile @backlog-mobile
  Scenario: Opening the parent of a fork
    Given the user is viewing "Try Stripe"
    When the user opens its parent thread
    Then "Plan billing" opens

  @desktop @mobile @backlog-mobile
  Scenario: A relative that is no longer available
    Given the parent of "Try Stripe" was deleted
    When the user looks at the relatives of "Try Stripe"
    Then the parent is shown as unavailable

  @desktop @mobile @backlog-mobile
  Scenario: Merging back needs finished work
    Given "Try Stripe" has no finished run
    When the user looks at merging "Try Stripe" back
    Then merging is unavailable until a run in the fork completes

  @desktop @mobile @backlog-mobile
  Scenario: Merging back from the fork opens the parent
    Given "Try Stripe" has a finished run
    When the user merges "Try Stripe" back into "Plan billing"
    Then "Plan billing" opens

  @desktop @mobile @backlog-mobile
  Scenario: The conversation shows where a fork came from
    Given the user is viewing "Try Stripe"
    When the user reads the start of the conversation
    Then it says the thread was forked from "Plan billing"
    And the user can open the source conversation from there

  @backlog @desktop
  Scenario: A thread's relatives include its subagents and the threads it exchanged context with
    Given "Plan billing" started the subagent "Tax tests" in a thread of its own
    And context was transferred between "Plan billing" and the thread "Research"
    When the user looks at the relatives of "Plan billing"
    Then "Tax tests" is listed as a subagent
    And "Research" is listed as a context transfer

  @backlog @desktop @priority-low
  Scenario: A thread is never its own relative
    Given context was transferred from "Plan billing" to "Plan billing"
    When the user looks at the relatives of "Plan billing"
    Then "Plan billing" is not listed

  @backlog @desktop @priority-low
  Scenario: Relatives are listed with the parent first and then the newest
    Given "Try Stripe" is a fork of "Plan billing"
    And "Try Stripe" has the forks "Webhooks" and "Refunds", made in that order
    When the user looks at the relatives of "Try Stripe"
    Then "Plan billing" is listed first
    And "Refunds" is listed before "Webhooks"

  @backlog @desktop @priority-low
  Scenario: Relatives do not move when their threads get new messages
    Given the relatives of "Plan billing" are listed
    When a relative receives a message or changes status
    Then the relatives stay in the order they were in

  # Upstream #29000: a deleted fork stayed in its parent's lineage as a bare id marked Queued. The
  # row now goes once the MC confirms the thread is gone; this replaces listing it last as unavailable.
  @mc @desktop @backlog-desktop @mobile @backlog-mobile
  Scenario: A deleted fork leaves its parent's relatives
    Given "Try Stripe" has the forks "Webhooks" and "Refunds"
    When the user deletes "Refunds" while "Try Stripe" is open
    Then "Refunds" is no longer among the relatives of "Try Stripe", then or after a restart
    And "Webhooks", archived forks and finished subagents are still listed

  # Upstream #29000: a relative the client has not loaded is not taken for deleted.
  @mc @desktop @backlog-desktop @mobile @backlog-mobile
  Scenario: A relative the client has not loaded yet keeps its row
    Given a fork of "Try Stripe" has not reached this client yet
    When the user looks at the relatives of "Try Stripe"
    Then the fork is listed by its title once the MC confirms it exists

  # Upstream #20747: opening a deleted thread from the timeline stays on the current thread.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Opening a related thread that was deleted stays where the user is
    Given the timeline of "Plan billing" links to a thread that has been deleted
    When the user opens the link
    Then "Plan billing" stays open
    And the user is told the thread is no longer available

  @backlog @desktop @priority-low
  Scenario: Relatives from archived threads are listed too
    Given "Try Stripe" is a fork of "Plan billing" and "Plan billing" is archived
    When the user looks at the relatives of "Try Stripe"
    Then "Plan billing" is listed with its current title

  @backlog @desktop
  Scenario: Subagents that have finished are kept under Previous agents
    Given "Plan billing" has the subagent "Tax tests" still working
    And "Plan billing" has the finished subagents "Docs" and "Lint", and "Lint" failed
    When the user looks at the relatives of "Plan billing"
    Then "Tax tests" is listed with the other relatives
    And "Docs" and "Lint" are under a closed "Previous agents" heading showing 2 and "1 failed"
    When the user opens the "Previous agents" heading
    Then "Docs" and "Lint" are listed

  # Upstream #29285: subagents running on another machine sat in a list of their own below
  # Previous agents, whether they were running or finished.
  @backlog @desktop
  Scenario: Subagents on another machine of the cluster are grouped with the local ones
    Given "Plan billing" has the subagent "Tax tests" working on the cluster machine "beast"
    And its subagent "Docs" finished on "beast"
    When the user looks at the relatives of "Plan billing"
    Then "Tax tests" is listed with the working relatives, marked as on "beast"
    And "Docs" is under "Previous agents"
    And the relatives are shown even when "Tax tests" is the only one working

  # Upstream #18603: a supervisor whose own turn ended while its worker ran moved under Previous agents.
  @backlog @desktop
  Scenario: A subagent waiting on its own worker is still listed as working
    Given "Plan billing" has the subagent "Tax tests"
    And "Tax tests" ended its own turn while a task it delegated is still running
    When the user looks at the relatives of "Plan billing"
    Then "Tax tests" is listed as working, with its task's progress and time
    And it moves under "Previous agents" only once its task has finished

  # Upstream #28326: a relative or side chat whose title was cut short only hinted what the row
  # does on hover, so its full title could not be read without opening it.
  @backlog @desktop
  Scenario: A relative's full title shows on hover
    Given "Plan billing" has a fork whose title is too long for its row
    When the user holds the pointer over the fork in the relatives of "Plan billing"
    Then the tip shows the fork's full title and what opening it does

  @backlog @desktop
  Scenario: A long list of relatives is shown a part at a time
    Given "Plan billing" has 20 forks
    When the user looks at the relatives of "Plan billing"
    Then the first 6 are listed and the user is offered "Show 12 more"
    When the user asks for more
    Then 12 more are listed

  @backlog @desktop @priority-low
  Scenario: A subagent relative shows how long it has worked and what it did
    Given "Plan billing" has the subagent "Tax tests" that started 3 minutes ago
    When the user looks at the relatives of "Plan billing"
    Then "Tax tests" is listed with how long it has worked
    When the user points at it
    Then its model, provider, status, latest word or result and project are shown

  # The branch is the child thread's own, read live: a task's new worktree is made on a
  # temporary branch that is renamed once the task is known.
  @desktop @mobile @tui @backlog-desktop @backlog-mobile
  Scenario: A subagent that works in a worktree of its own shows its branch
    Given "Plan billing" delegated "Tax tests" into a new worktree on branch "task/tax-tests"
    When the user looks at the relatives of "Plan billing"
    Then "Tax tests" is listed with the branch "task/tax-tests"
    # a subagent on its parent's branch shows no branch of its own

  @backlog @desktop
  Scenario: A fork can be merged back while its latest turn waits for its checkpoint
    Given "Try Stripe" is a fork whose latest turn has finished and is capturing its checkpoint
    When the user looks at merging "Try Stripe" back
    Then that latest turn is the one merged
    And an older checkpointed turn is not offered in its place

  @backlog @desktop
  Scenario: A fork cannot be merged back while a newer turn is starting or running
    Given "Try Stripe" has a finished run and a newer run that is starting
    When the user looks at merging "Try Stripe" back
    Then merging is unavailable until that run settles

  @backlog @desktop @priority-low
  Scenario: The user disconnects a thread's agent session from its relatives
    Given "Plan billing" has an agent session that is neither stopped nor failed
    When the user chooses "Disconnect agent session" from the thread's lineage actions
    Then the agent session is stopped
    And the thread and its history are kept

  @backlog @desktop
  Scenario: A thread without a live agent session has nothing to disconnect
    Given the agent session of "Plan billing" is stopped
    When the user looks at the lineage actions of "Plan billing"
    Then "Disconnect agent session" is not offered

  # Upstream #23753: a merge back or disconnect that failed showed nothing; it now shows the error, and a retry clears it.
  @shared @backlog-desktop @backlog-mobile
  Scenario Outline: A lineage action that fails says why
    Given the MC rejects the next attempt to <action> "Try Stripe"
    When the user chooses to <action> "Try Stripe"
    Then the user sees the MC's error
    And the error goes away when the user tries again

    Examples:
      | action                                  |
      | merge back into "Plan billing"          |
      | disconnect the agent session of         |

  # Upstream #22075: a forked Claude thread lost the context count and Compact until it reported usage.
  @backlog @mc @desktop
  Scenario: A fork keeps its source's context usage until it reports its own
    Given "Plan billing" used 60% of its context at the turn the user chooses
    When the user forks "Plan billing" at that turn
    Then the fork shows 60% of its context used and offers Compact
    And a fork handed to another provider does not reuse it

  # Upstream #27436: clicking a deleted remote parent in a child thread's Lineage panel abandoned the child for an empty view with no message.
  @backlog @desktop
  Scenario: Clicking a deleted parent in Lineage keeps the child thread open
    Given a delegated child thread's parent thread on another environment has been deleted
    When the user clicks the parent row in the child thread's Lineage panel
    Then the child thread stays open and tells the user the parent thread is no longer available
