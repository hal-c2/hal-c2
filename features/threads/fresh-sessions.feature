# Sources:
#   https://github.com/pingdotgg/t3code/pull/39132
#   https://github.com/pingdotgg/t3code/pull/38873
#   https://github.com/pingdotgg/t3code/pull/38844
#   https://github.com/pingdotgg/t3code/pull/38824
#   https://github.com/pingdotgg/t3code/pull/30323
#   https://github.com/pingdotgg/t3code/pull/30325
#   mc/orchestration/provider-handoff.feature (the handoffs a fresh session bounds)
#   mc/orchestration/mcp-thread-tools.feature (the thread send tool)

Feature: Fresh sessions in the same thread
  A thread normally continues one provider conversation. A fresh session starts a new
  provider conversation in the same thread, with nothing handed over, so a long-lived
  thread can start over without becoming a new thread.

  Background:
    Given a connected environment with the thread "Triage" on Claude

  # Upstream #30323: a fresh send starts a brand-new provider conversation with no handoff.
  @mc @priority-high
  Scenario: A message sent fresh starts a new provider conversation in the thread
    Given "Triage" has several finished turns
    When a message is sent to "Triage" as a fresh session
    Then the agent starts a new conversation with none of the earlier turns handed over
    And the thread keeps its earlier turns in its history
    And the old Claude session is released once its background work is done

  # Upstream #30323: the latest fresh session is a boundary for every later handoff.
  @mc @priority-high
  Scenario Outline: Nothing from before a fresh session comes back when <later>
    Given "Triage" ran on Codex, then on Claude, and then started a fresh session on Claude
    When <later>
    Then the agent is given only the turns since the fresh session

    Examples:
      | later                                          |
      | the user switches "Triage" back to Codex       |
      | the agent's session is lost and restarted      |
      | a message queued behind the fresh session runs |

  # Upstream #30323: a message queued before the fresh one joins the new conversation.
  @mc
  Scenario: A message queued before a fresh session runs in the new conversation
    Given "Triage" is working with "also update docs" queued
    When a message is sent to "Triage" as a fresh session
    Then the fresh message waits for the current turn instead of steering it
    And "also update docs" runs in the new conversation after it

  # Upstream #38824: a background command started before "/clear" woke the old session as it
  # finished, and the user's next message went there.
  @mc @backlog @priority-high
  Scenario: Background work from before a fresh session does not take the next message back
    Given "Triage" left a background command running in its old session and then started a fresh session
    When the command finishes and wakes the old session
    And the user sends "What did I just ask?" in "Triage"
    Then the message goes to the fresh session

  # Upstream #30323
  @mc
  Scenario: A fresh session is refused while a fork or a merge back is pending
    Given a merge back into "Triage" is pending
    When a message is sent to "Triage" as a fresh session
    Then it is refused with the reason

  # Upstream #38844: "/clear" in a fork nobody had written in was always refused. The passing
  # scenario above still says a pending fork refuses a fresh message.
  @mc @shared @backlog
  Scenario: A fresh message in a fork that has not run yet starts it without its history
    Given the user forked "Triage" as "Try again" and has sent nothing in the fork
    When the user sends "/clear" and then "start over" in "Try again"
    Then the fork's first turn runs with none of the history of "Triage"
    And a later ordinary message does not bring that history back
    But a scheduled fresh run in a fork that has not run yet is still refused

  # Upstream #38873: the refusal said the merge was still being applied, so users waited for
  # something that only their next ordinary message does.
  @mc @shared @backlog @priority-low
  Scenario: A fresh message refused by a waiting merge back says what to do
    Given a merge back into "Triage" waits for the thread's next message
    When the user sends a message after "/clear"
    Then the refusal tells the user to send a message without "/clear" first
    And the merged work still goes with that message

  # Upstream #30325: /clear in the composer arms a fresh session for the next message.
  @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: /clear makes the next message start a fresh session
    When the user sends "/clear" in "Triage"
    Then the composer says the next message starts a fresh session
    When the user sends "start over on the billing bug"
    Then it starts a fresh session
    And the history shows a "New session" divider above it

  # Upstream #30325
  @shared @backlog-desktop @backlog-mobile
  Scenario: Dismissing the fresh-session notice keeps the current session
    Given the user sent "/clear" in "Triage"
    When the user dismisses the notice that the next message starts fresh
    Then the next message continues the current session

  # Upstream #30325: HAL-C2's /clear replaces the provider's own, which would clear a session
  # HAL-C2 still treats as live.
  @shared @backlog-desktop @backlog-mobile
  Scenario: The command list offers HAL-C2's /clear, not the provider's
    When the user types "/clear" in the composer of "Triage"
    Then the suggestions show one "/clear", which starts a fresh session

  # Upstream #30325: the phone keeps /clear with the draft and restores it with a refused message.
  @backlog @mobile
  Scenario: A refused fresh message comes back to the draft still fresh
    Given the user sent "/clear" and then "start over" from the phone
    When the MC refuses "start over"
    Then the draft holds "start over" and still starts a fresh session

  # Upstream #39132: the main thread's digest, waiting since a side chat's failed first message, reached the fresh session.
  @backlog @mc
  Scenario Outline: A fresh session in a side chat leaves its thread's history behind after a failed start
    Given the first message of a side chat of "Triage" failed before the agent took it
    When the user sends "/clear" and then "start over" in the side chat <when>
    Then the agent is given "start over" and nothing from "Triage"
    And the message after it brings nothing from "Triage" either

    Examples:
      | when                                      |
      | once the agent works again                |
      | while the failed message is still running |

  # Upstream #30325
  @shared @backlog-desktop @backlog-mobile
  Scenario: /clear is not offered by an MC that cannot start fresh sessions
    Given "Triage" is on an MC that does not report fresh sessions
    When the user types "/" in the composer
    Then "/clear" is not among the suggestions

  # Upstream #30325: agents can send fresh too.
  @mc
  Scenario: An agent sends a message to another thread as a fresh session
    Given an agent in "Plan billing" may write to "Triage"
    When it sends "summarise today's errors" to "Triage" as a fresh session
    Then "Triage" starts a fresh session with that message
