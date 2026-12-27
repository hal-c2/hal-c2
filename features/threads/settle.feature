# Sources:
#   https://github.com/pingdotgg/t3code/pull/33214
#   https://github.com/pingdotgg/t3code/pull/36303
#   https://github.com/pingdotgg/t3code/pull/32400
#   https://github.com/pingdotgg/t3code/pull/32401
#   https://github.com/pingdotgg/t3code/pull/33095
#   https://github.com/pingdotgg/t3code/pull/21271
#   https://github.com/pingdotgg/t3code/pull/17547
#   https://github.com/pingdotgg/t3code/pull/16674
#   docs/user/thread-sidebar.md (Settling, Auto-settle rules)
#   https://github.com/pingdotgg/t3code/pull/11846 (per-thread Auto-settle behavior: Enabled, Disabled)
#   apps/web/src/components/threadActionMenu.logic.ts (Settle thread, Un-settle thread)
#   apps/web/src/components/ChatView.tsx (settled notice in the open thread)
#   apps/web/src/components/settings/SettingsPanels.tsx (General: auto-settle rules)
#   packages/qml/HalC2/Bricks/Sidebar.qml (Settled section, settled limit)
#   packages/qml/HalC2/Bricks/SidebarThreadRow.qml (Settle, Un-settle)
#   apps/desktop-qt/src/native/ThreadNoticeController.cpp (settled notice), ThreadMenuController.cpp (Auto-settle behavior)
#   apps/tui/src/components/Sidebar.logic.ts (Settled section, paging)
#   apps/tui/src/commands.ts (Settle, Un-settle)
#   packages/contracts/src/orchestrationV2.ts (thread.settle, thread.auto-settle, thread.unsettle, thread.settled, thread.unsettled)
#   apps/server-ex/lib/hal_c2/orchestration.ex (settle, unsettle)
#   apps/server-ex/lib/hal_c2/orchestration/settlement.ex
#   https://github.com/pingdotgg/t3code/pull/15024
#   https://github.com/pingdotgg/t3code/pull/24760
#   https://github.com/pingdotgg/t3code/pull/24830
#   https://github.com/pingdotgg/t3code/pull/26395
#   https://github.com/pingdotgg/t3code/pull/29025
#   https://github.com/pingdotgg/t3code/pull/19665
#   https://github.com/pingdotgg/t3code/pull/24891

Feature: Settling threads
  Settling marks a thread as done without archiving it. Threads also settle on their own
  after a quiet spell or when their pull request merges.

  Background:
    Given a connected environment with the idle thread "Ship checkout" in the project "shop"

  @desktop @tui
  Scenario: Settling a thread
    When the user settles "Ship checkout"
    Then "Ship checkout" moves to the settled section

  @desktop @tui
  Scenario: Un-settling a thread
    Given "Ship checkout" is settled
    When the user un-settles "Ship checkout"
    Then "Ship checkout" returns to the top of the active threads

  @desktop
  Scenario: An open settled thread says so and can be un-settled there
    Given "Ship checkout" is settled
    When the user opens "Ship checkout"
    Then the thread says "This thread is settled" and that sending a message un-settles it
    When the user chooses "Un-settle"
    Then "Ship checkout" returns to the active threads

  @desktop
  Scenario: An un-settle that fails is reported
    Given the user has opened "Ship checkout", which is settled
    And the environment rejects the un-settle
    When the user chooses "Un-settle"
    Then the user is told "Failed to un-settle thread" with the reason
    And "Ship checkout" stays settled

  @desktop
  Scenario: A settled thread that woke earlier does not say it woke
    Given "Ship checkout" woke from a snooze and was then settled
    When the user opens "Ship checkout"
    Then the thread says it is settled
    And it does not say it woke from a snooze

  @tui
  Scenario: Settling reports the result
    When the user settles "Ship checkout" from the command palette
    Then the status line reads "Settled."

  @tui
  Scenario: A failed settle is reported
    Given the environment rejects the settle
    When the user settles "Ship checkout"
    Then the status line reports that the settle failed and why
    And "Ship checkout" stays active

  @desktop @mobile
  Scenario: Settling a pinned thread removes the pin
    Given "Ship checkout" is pinned
    When the user settles "Ship checkout"
    Then "Ship checkout" is settled and no longer pinned

  @desktop @mobile
  Scenario: Settling dismisses questions the agent is waiting on
    Given the agent in "Ship checkout" asked a question in the background
    When the user settles "Ship checkout"
    Then the question is dismissed

  # Upstream #17547: the server's confirmation brought the old wake time back; settling now
  # clears the snooze where it is stored.
  @desktop @mobile
  Scenario: Settling a snoozed thread ends the snooze
    Given "Ship checkout" is snoozed until tomorrow
    When the user settles "Ship checkout"
    Then "Ship checkout" is settled and no longer snoozed

  @desktop @tui
  Scenario: A thread whose pull request merges moves to the settled section on its own
    Given "Ship checkout" is linked to a pull request
    When the pull request is merged on GitHub
    Then "Ship checkout" moves to the settled section without the user settling it

  @mobile
  Scenario: A thread whose pull request merges leaves the phone's active list on its own
    Given "Ship checkout" is linked to a pull request
    When the pull request is merged on GitHub
    Then "Ship checkout" is shown as settled on the phone

  # Upstream #11846: per-thread auto-settle switch
  @shared
  Scenario: A thread's auto-settle can be turned off and back on
    When the user turns auto-settle off for "Ship checkout"
    Then "Ship checkout" stays out of automatic settling
    When the user turns auto-settle on for "Ship checkout"
    Then "Ship checkout" settles automatically again after a quiet spell

  # Upstream #11846: per-thread auto-settle switch
  @shared
  Scenario: Settling a thread with auto-settle off still works
    Given "Ship checkout" has auto-settle turned off
    When the user settles "Ship checkout"
    Then "Ship checkout" moves to the settled section

  @mc
  Scenario: A thread settles after a quiet spell
    Given the auto-settle rule is "after 3 days of inactivity"
    When "Ship checkout" has had no activity for 3 days
    Then "Ship checkout" is settled automatically

  @mc
  Scenario: A thread settles when its pull request merges
    Given "Ship checkout" is linked to a pull request
    When the pull request is merged
    Then "Ship checkout" is settled automatically

  @mc
  Scenario: A closed pull request settles an idle thread
    Given "Ship checkout" is linked to a pull request
    And the user has not written since the pull request was closed
    When the settle sweep runs
    Then "Ship checkout" is settled automatically

  # An open pull request, linked or found on the branch, holds off inactive settling only
  # while "Keep threads with a PR" is on (upstream #24617), which it is not by default.
  @mc
  Scenario: An open pull request found on the branch does not keep a quiet thread active
    Given "Ship checkout" is on a branch with an open pull request
    And the auto-settle rule is "after 3 days of inactivity"
    When "Ship checkout" has had no activity for 3 days
    Then "Ship checkout" is settled automatically

  # Upstream #26395: a watch on a pull request that has already merged is no longer work the
  # thread waits on, so the thread settles when its turn ends instead of on the next sweep.
  # A closed pull request still holds it, because the agent is woken for the close.
  # Upstream #33214: an open pull request only holds the thread for pending checks.
  @mc @priority-high
  Scenario Outline: A watch with pending checks releases the thread on merge
    Given the agent in "Ship checkout" is watching its pull request with checks pending
    And the pull request <state>
    When the agent's turn ends
    Then "Ship checkout" <result>

    Examples:
      | state                                     | result                     |
      | merged during the turn                    | is settled right away      |
      | was closed without merging                | stays active for the agent |
      | merged and the agent waits on CI after it | stays active               |

  # hal-c2#3104: the wait outlives the turn, and nothing but its end releases the thread.
  @mc @priority-high
  Scenario: A thread that waited on CI after its merge settles as the wait ends
    Given the agent in "Ship checkout" is watching its pull request with checks pending
    And the pull request merged and the agent waits on CI after it
    When the agent's turn ends
    And the agent's wait on CI ends
    Then "Ship checkout" is settled right away

  @mc
  Scenario Outline: Work in progress keeps a thread from settling on its own
    Given "Ship checkout" has had no activity for 3 days
    And "Ship checkout" <state>
    When the settle sweep runs
    Then "Ship checkout" stays active

    Examples:
      | state                                     |
      | has an agent run in progress              |
      | is waiting for an approval or an answer   |
      | is still snoozed                          |
      | received a message from the user just now |

  @mc
  Scenario: A thread resumed after its pull request merged does not settle again from that merge
    Given "Ship checkout" was linked to a pull request that merged last week
    When the user sends a new message in "Ship checkout"
    And the settle sweep runs
    Then "Ship checkout" stays active

  @mc
  Scenario: Un-settling keeps a thread from settling until there is new activity
    Given "Ship checkout" settled automatically
    When the user un-settles "Ship checkout"
    And the settle sweep runs
    Then "Ship checkout" stays active

  # Upstream #16674: inactivity restarts after a snoozed thread wakes
  @mc @priority-low
  Scenario Outline: A snoozed thread that wakes starts its quiet spell again
    Given the auto-settle rule is "after 1 day of inactivity"
    And "Ship checkout" has been snoozed for 3 days with no activity
    When <wake>
    And the settle sweep runs
    Then "Ship checkout" stays active
    And it settles only after a further day with no activity

    Examples:
      | wake                                  |
      | the user wakes "Ship checkout"        |
      | the snooze of "Ship checkout" ends    |
      | the user pins "Ship checkout"         |

  @mc
  Scenario: An automatic settle that races new activity is dropped
    Given the settle sweep decided to settle "Ship checkout"
    When the user writes in "Ship checkout" before the settle is applied
    Then "Ship checkout" stays active

  @mc
  Scenario: A project can have its own quiet spell
    Given the environment settles threads after 3 days
    And the project "shop" settles threads after 1 day
    When "Ship checkout" has had no activity for 1 day
    Then "Ship checkout" is settled automatically

  @mc
  Scenario: Changing the rules does not reopen settled threads
    Given "Ship checkout" settled automatically after 3 days
    When the user changes the rule to "after 7 days of inactivity"
    Then "Ship checkout" stays settled

  @mc
  Scenario: The settle sweep runs again when something relevant changes
    When an agent run ends, a pull request changes or the auto-settle settings change
    Then the settle sweep runs without waiting for the next minute

  # docs/user/thread-sidebar.md says pinning does not prevent automatic settlement, but
  # both servers skip pinned threads and HAL-C2 keeps that: a pin means "leave this alone".
  # The docs line is stale. Engine detail: mc/orchestration/auto-settle.feature.
  @mc
  Scenario: A pinned thread is never settled on its own
    Given "Ship checkout" is pinned
    And the auto-settle rule is "after 3 days of inactivity"
    When "Ship checkout" has had no activity for 3 days
    Then "Ship checkout" stays active and pinned

  @desktop @mobile
  Scenario Outline: Choosing auto-settle rules for an environment
    When the user sets auto-settle to <rule> for <scope>
    Then threads on <affected> follow the new rule

    Examples:
      | rule                | scope                  | affected          |
      | after 7 days        | the environment "home" | "home" only       |
      | never on inactivity | all environments       | every environment |
      | when the PR merges  | all environments       | every environment |

  @desktop @mobile
  Scenario: Different rules across environments are shown as mixed
    Given "home" settles after 3 days and "work" settles after 7 days
    When the user looks at the auto-settle rules for all environments
    Then the quiet spell is shown as mixed

  @desktop @mobile
  Scenario: An offline environment keeps its auto-settle rules
    Given the environment "work" is offline
    When the user changes the auto-settle rules for all environments
    Then "work" keeps its previous rules
    And the user can see "work" was not updated

  # Upstream #15024: threads settle as soon as an agent merges their pull request
  # Upstream #24760: the pull request is read when the merge command ends, not when the run ends.
  @mc
  Scenario: A thread settles when the agent merges its own pull request from a shell
    Given the agent ran gh pr merge or close, or the glab equivalent
    When the command ends
    Then the pull request is read fresh before the run ends
    And the thread settles as soon as its turn ends

  # Upstream #32400: glab's "mr accept" alias for "mr merge" was not seen as a merge.
  @mc
  Scenario Outline: A GitLab merge by any of glab's spellings counts as a shell merge
    Given the thread is linked to an open merge request
    When the agent runs "<command>" and the command ends
    Then the merge request is read fresh before the run ends

    Examples:
      | command         |
      | glab mr merge 7 |
      | glab mr accept 7 |

  # Upstream #32401: tea's "pull" and "m" aliases were not seen as a merge or close.
  @mc @plugin-forgejo
  Scenario Outline: A Forgejo or Gitea merge by any of tea's spellings counts as a shell merge
    Given the thread is linked to an open pull request on Forgejo
    When the agent runs "<command>" and the command ends
    Then the pull request is read fresh before the run ends

    Examples:
      | command          |
      | tea pulls merge 7 |
      | tea pull merge 7  |
      | tea pr m 7        |
      | tea pull close 7  |

  # Upstream #24830: a branch pull request the thread never linked was read from a minute-old
  # cache, so the thread showed in the inbox and only settled later.
  @mc
  Scenario: A thread settles at once after a shell merge of a pull request it never linked
    Given the thread's branch has an open pull request that is not linked to it
    When the agent merges it with gh pr merge and the turn ends
    Then the branch's pull request is read fresh
    And the thread settles within two seconds of its turn ending

  # Upstream #24760: background work ending only got noticed by the once-a-minute sweep.
  @mc
  Scenario: A thread is checked for settling as soon as its background work ends
    Given a thread whose turn ended while a subagent still worked
    When the subagent finishes
    Then the thread is checked for settling at once, without waiting for the next sweep
  # Upstream #21271: subagent threads copied the parent's pin, so they never settled and the
  # sidebar, which hides them, gave no way to unpin them.
  @mc
  Scenario: A subagent thread of a pinned thread is not pinned
    Given "Cart totals" is pinned
    When its agent starts a subagent thread or delegates a task
    Then the new thread is not pinned
    And "Cart totals" stays pinned
    And the new thread settles once "Cart totals" settles and the new thread is idle


  # Upstream #29025: the per-thread menu offered "Enabled", which only meant "follow the
  # environment's rules" and stayed checked while auto-settle was off in Settings.
  @backlog @shared @priority-low
  Scenario: A thread's auto-settle choices say what they do
    When the user opens the auto-settle choices of "Ship checkout"
    Then the choices are "Follow settings" and "Never"
    And "Follow settings" is chosen
  # Upstream #19665: subagent threads were swept on their own, empty ones never settled, and their
  # pull requests were looked up for nothing. They now settle with their parent.
  @mc
  Scenario Outline: A subagent thread settles once its parent <ends> and it is idle
    Given "Cart totals" has an idle subagent thread
    When "Cart totals" <ends>
    Then the subagent thread settles
    And no pull request is looked up for the subagent thread

    Examples:
      | ends                                                    |
      | settles                                                 |
      | is archived                                             |
      | is deleted                                              |
      | is settled by the user while settling on its own is off |
  # Upstream #33095: settled threads are left out of the pull request sweep, so a thread settled
  # just before its pull request merged kept showing it open.
  @mc
  Scenario: Settling a thread reads its pull request's state once more
    Given thread "Cart totals" is linked to pull request 42, which merges as the thread is settled
    When the user settles "Cart totals"
    Then "Cart totals" shows pull request 42 as merged

  # Upstream #36303: auto-settle days save when editing ends.
  @backlog @shared @priority-low
  Scenario: Auto-settle days save when editing ends
    Given the user is changing the delay from 14 to 30 days
    When the user types the first digit
    Then the saved delay remains 14 days
    When the user finishes entering 30 and leaves the setting
    Then the saved delay is 30 days

  # Upstream #36303: Escape discards an unfinished auto-settle delay.
  @backlog-desktop @desktop @tui @priority-low
  Scenario: Escape discards an unfinished auto-settle delay
    Given the user has partly edited a delay of 14 days
    When the user presses Escape
    Then Settings stays open with the delay restored to 14 days

  # Upstream #24891: held automatic messages from other agents or scheduled tasks blocked settling
  # a thread just like queued human messages.
  @mc
  Scenario: Held automatic agent or scheduled messages do not block settling a thread
    Given an idle thread has held automatic messages from another agent or a scheduled task
    When the user settles the thread
    Then settling is allowed
    But if the thread has a queued human message, settling remains blocked
