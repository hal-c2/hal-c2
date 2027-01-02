# Sources:
#   https://github.com/pingdotgg/t3code/pull/38323
#   https://github.com/pingdotgg/t3code/pull/32213
#   https://github.com/pingdotgg/t3code/pull/32907
#   https://github.com/pingdotgg/t3code/pull/37228
#   https://github.com/pingdotgg/t3code/pull/38350
#   https://github.com/pingdotgg/t3code/pull/31931
#   https://github.com/pingdotgg/t3code/pull/32117
#   https://github.com/pingdotgg/t3code/pull/31360
#   https://github.com/pingdotgg/t3code/pull/36932
#   https://github.com/pingdotgg/t3code/pull/32315
#   https://github.com/pingdotgg/t3code/pull/29752
#   https://github.com/pingdotgg/t3code/pull/26901
#   https://github.com/pingdotgg/t3code/pull/31114
#   https://github.com/pingdotgg/t3code/pull/31709
#   https://github.com/pingdotgg/t3code/pull/33160
#   docs/orchestration-v2/thread-lineage-and-context-transfer.md (upstream: side chats are hidden forks)
#   threads/fork-and-lineage.feature (forks and Bring back, which side chats build on)
#   https://github.com/pingdotgg/t3code/pull/32929
#   https://github.com/pingdotgg/t3code/pull/34686
#   https://github.com/pingdotgg/t3code/pull/34845

Feature: Side chats beside a thread
  A side chat asks about a thread without derailing it. It is a hidden fork that opens beside
  the thread with its own composer while the thread keeps running, and it can bring its answer
  back into the thread's next message.

  Background:
    Given a connected environment with the thread "Plan billing"

  # Upstream #26901: side chats, after Claude Code's /btw, Codex's /side and Cursor's side chats.
  @backlog-desktop @backlog-mobile @shared @priority-high
  Scenario Outline: The user opens a side chat beside the thread
    When the user <starts> in "Plan billing"
    Then a side chat of "Plan billing" opens beside it with its own composer
    And "Plan billing" keeps running

    Examples:
      | starts                                        |
      | sends "/side why add clamp next to sum?"      |
      | sends "/btw why add clamp next to sum?"       |
      | chooses "Side chat" where new tabs are opened |

  # Upstream #26901
  @backlog-desktop @backlog-mobile @shared
  Scenario Outline: A side chat cannot be started from <place>
    Given <place>
    Then the user is not offered a side chat

    Examples:
      | place                                                     |
      | a side chat                                               |
      | a subagent's thread, local or delegated from another MC   |
      | a thread whose worktree is still being set up             |
      | a thread on an MC that does not support side chats        |

  # Upstream #26901
  @mc @priority-high
  Scenario: A side chat of a running thread knows what the run is doing
    Given the agent is still working in "Plan billing" after an earlier run finished
    When the user opens a side chat and asks a question
    Then the side chat starts from the last finished run of "Plan billing"
    And its first message carries a digest of the run in progress, at most 8,000 characters
    And it is told how to read the thread for its live state

  # Upstream #26901
  @mc
  Scenario: A side chat of a thread in its first run gets that run as its whole context
    Given "Plan billing" is in its first run and has nothing finished
    When the user opens a side chat and asks a question
    Then the side chat's first message carries a digest of that run as its context

  # Upstream #31114: side chats forced Supervised at creation, on the first message and at
  # provider start; they now copy the thread's permission mode (this replaces #26901's rule).
  @backlog-desktop @backlog-mobile @mc @shared @priority-high
  Scenario Outline: A side chat starts with its thread's permission mode
    Given "Plan billing" runs in <mode>
    When the user asks a side chat of it a question
    Then the side chat's first turn runs in <mode>
    And changing the permission mode of "Plan billing" later leaves the side chat's own

    Examples:
      | mode              |
      | full access       |
      | auto-accept edits |
      | supervised        |

  # Upstream #31114: the side chat's own permission picker works on its own.
  @backlog-desktop @backlog-mobile @shared
  Scenario: A side chat's permission mode can be changed on its own
    Given a side chat of "Plan billing" runs in full access
    When the user switches the side chat to supervised
    Then the side chat's next turn asks before it acts
    And "Plan billing" stays in full access

  # The MC's part of the scenario above.
  @mc
  Scenario: Switching a side chat's permission mode leaves its thread's alone
    Given a side chat of "Plan billing" was started in full access
    When the side chat is switched to supervised
    Then the next turn of the side chat waits for the user before it acts
    And the next turn of "Plan billing" runs in full access

  # Upstream #32315: a side chat took the thread's stored settings, not ones changed in its composer but not yet sent.
  @backlog-desktop @backlog-mobile @shared @mobile
  Scenario: A side chat starts with the settings its thread's composer would send
    Given "Plan billing" last ran in full access on "GPT-5.5" with high effort
    And the user switched its composer to supervised, "Haiku" and low effort without sending
    When the user asks a side chat of it a question
    Then the side chat's first turn runs in supervised on "Haiku" with low effort

  # Upstream #29752: a side chat's first message compared its model with the parent's latest turn,
  # so it opened with a model change from a run it never showed.
  @backlog-desktop @backlog-mobile @mc @shared
  Scenario: A side chat's first message shows no model change from its thread
    Given the latest turn of "Plan billing" ran on "GPT-5.5"
    When the user asks a side chat of it a question on "Haiku"
    Then the side chat's first message shows no change of model
    But a later side chat message on another model shows the change from the side chat's own turn

  # Upstream #26901
  @mc
  Scenario: A side chat records no checkpoints of the files it shares with its thread
    When the user asks a side chat of "Plan billing" a question
    Then the side chat records no checkpoints of the files it shares with "Plan billing"

  # Upstream #26901
  @mc
  Scenario: Rewinding files waits while a side chat may have touched them
    Given a side chat of "Plan billing" is running, or has run a command, changed a file or called a tool
    Then rewinding "Plan billing" with its files is unavailable
    When the user deletes the side chat
    Then rewinding "Plan billing" with its files is available again

  # Upstream #26901
  @backlog-desktop @backlog-mobile @shared @priority-high
  Scenario: Bringing a side chat back adds it to the thread's next message
    Given a side chat of "Plan billing" has finished answering
    And "Plan billing" is not running
    When the user chooses "Bring back" in the side chat
    Then the side chat's work goes with the next message of "Plan billing"
    And while "Plan billing" runs, "Bring back" is unavailable and the MC refuses it

  # The MC's part of the scenario above: a client that still offers it is refused.
  @mc
  Scenario: The MC refuses to bring a side chat back into a thread at work
    Given a side chat of "Plan billing" has an answer
    When "Plan billing" starts a turn as the side chat is brought back
    Then the MC refuses it because "Plan billing" is not idle
    And its next message has nothing of the side chat
    And the side chat can be brought back once "Plan billing" is done

  # Upstream #38323: bringing a side chat back copied a summary and had to wait for the thread to be idle.
  # It replaces "Bring back" above once the clients carry it.
  @backlog @shared @priority-high
  Scenario: A side chat is added to its thread's message while the thread works
    Given the user has sent a message in a side chat of "Plan billing"
    And "Plan billing" is running
    When the user adds the side chat to "Plan billing" twice
    Then the draft of "Plan billing" holds one reference to the side chat
    And once it is sent the agent of "Plan billing" can read the side chat through it
    And choosing the reference opens the side chat beside the thread

  # Upstream #26901
  @mc
  Scenario: Side chats stay out of every list
    Given "Plan billing" has a side chat
    Then the side chat is not in the thread list, search, the command palette, pull request links, the activity feed or an agent's thread list
    And its approvals and questions show on the row of "Plan billing"

  # Upstream #26901
  @backlog-desktop @backlog-mobile @shared
  Scenario: A side chat is reopened from its thread's details
    Given "Plan billing" has a side chat the user closed
    When the user opens the side chats in the details of "Plan billing"
    Then the user can reopen it beside the thread
    And reopening the last closed tab reopens it too

  # Upstream #32907: going from a side chat's subagent to its parent opened the side chat as a page
  # of its own, away from its thread.
  @backlog @desktop
  Scenario: The parent of a side chat's subagent opens beside the side chat's thread
    Given a side chat of "Plan billing" started a subagent and the user is looking at the subagent
    When the user opens the subagent's parent
    Then "Plan billing" opens with the side chat beside it

  # Upstream #26901
  @backlog-desktop @backlog-mobile @shared @mc
  Scenario Outline: A side chat is deleted when <when>
    Given "Plan billing" has a side chat
    When <when>
    Then the side chat is deleted

    Examples:
      | when                                              |
      | the user closes it before sending anything        |
      | the user deletes it from its header               |
      | "Plan billing" is deleted                         |

  # Upstream #32213: an archived thread's side chats kept working with no way to reach them.
  @backlog @mc @shared
  Scenario: Archiving a thread archives its side chats and stops their work
    Given "Plan billing" has a side chat whose agent is working and a message queued behind it
    When the user archives "Plan billing"
    Then the side chat is archived with it
    And the side chat's agent is stopped and its queued message is cancelled

  # Upstream #32213: unarchiving brings back what the archive took along, and no more.
  @backlog @mc @shared
  Scenario: Unarchiving a thread brings back only the side chats archived with it
    Given the user archived one side chat of "Plan billing" by itself
    And another side chat was archived together with "Plan billing"
    When the user unarchives "Plan billing"
    Then the side chat archived together with it is listed in its details again
    And the side chat archived by itself stays archived

  # Upstream #32213: one busy side chat used to fail the whole archive.
  @backlog @mc
  Scenario: A side chat waiting on delegated work does not keep its thread from being archived
    Given a side chat of "Plan billing" waits on a task it delegated
    When the user archives "Plan billing"
    Then "Plan billing" is archived
    And that side chat stays active and can still receive the task's result

  # Upstream #31709: the phone starts side chats with /side and /btw; on a phone the side chat
  # opens as a page of its own, on a tablet beside the thread.
  @backlog @mobile
  Scenario: A side chat started on the phone opens as its own page
    When the user sends "/side why add clamp next to sum?" in "Plan billing" on the phone
    Then a side chat of "Plan billing" opens as a page of its own with the question sent
    And the side chat is listed under the side chats of "Plan billing"

  # Upstream #31709: typed where it is not offered, /side says why it cannot start.
  @backlog-desktop @backlog-mobile @shared
  Scenario: A side chat typed where one cannot start says why
    Given "Plan billing" has no message yet
    When the user sends "/side why add clamp next to sum?" in "Plan billing"
    Then the user is told why a side chat cannot start
    And nothing is sent to "Plan billing"

  # Upstream #31709: as on the desktop, a side chat question is text only.
  @backlog-desktop @backlog-mobile @shared @priority-low
  Scenario: A side chat question carries no attachments
    Given the draft of "Plan billing" holds "/side what is this?" and an image
    When the user sends it
    Then the user is told a side chat takes text only
    And the draft keeps the image

  # Upstream #38350: an image, file or reference had to be taken off before "/side" was accepted.
  # Replaces "A side chat question carries no attachments" above, which the TUI passes today, once a
  # client carries this.
  @shared @backlog
  Scenario: A side chat question carries the draft's attachments and references
    Given the draft of "Plan billing" holds "/side what is this?", an image and a file reference
    When the user starts the side chat with it
    Then the side chat's first message is "what is this?" with the image and the reference
    And the draft of "Plan billing" is empty

  # Upstream #38350: a side chat that failed to start must not lose what was sent to it.
  @shared @backlog
  Scenario: A side chat that does not start gives its question back
    Given the user started a side chat of "Plan billing" with a question and an image
    And the user has since typed "and the totals?" in the draft
    When the side chat cannot be started
    Then the draft holds the question, the image and "and the totals?"

  # Upstream #26901: the phone lists them to answer them.
  @backlog @mobile
  Scenario: The phone lists a thread's side chats so their approvals can be answered
    Given a side chat of "Plan billing" waits for an approval
    When the user opens "Plan billing" on the phone
    Then its side chats are listed
    And the user can open the side chat and answer the approval

  # Upstream #32929: a new side chat focused its "Bring back" button, so typing went nowhere.
  @backlog @desktop @priority-low
  Scenario Outline: A new side chat focuses its message input
    When the user opens a new side chat of "Plan billing" from <entry>
    And the user types "hi"
    Then the side chat's message input shows "hi"

    Examples:
      | entry               |
      | the side panel      |
      | its keybinding      |
      | the command palette |
  # Upstream #33160: Go to source on a side chat's quote opened it away from the parent.
  @backlog-desktop @backlog-mobile @shared
  Scenario: Going to the source of a side chat's quote shows it in the parent
    Given a side chat quotes a paragraph of its parent thread
    When the user chooses Go to source on the quote
    Then the parent thread shows that paragraph
    And the side chat stays open beside it
  # Upstream #34686: an abandoned worktree setup from an earlier attempt kept blocking side chats
  # even after a later run completed on the thread.
  @backlog-desktop @backlog-mobile @shared
  Scenario: Side chats open after an earlier abandoned worktree setup is superseded by a completed run
    Given a thread had an earlier worktree setup abandoned before a later run completed
    When the user opens a side chat beside that thread
    Then the side chat opens normally

  # Upstream #34845: forking a side chat while the parent thread was busy failed to recover parent
  # history or showed a misleading same-model context handoff row.
  @backlog-desktop @backlog-mobile @mc @shared
  Scenario: A side chat forked while its parent is busy recovers parent history cleanly
    Given a parent thread has prior turns and is currently running a turn
    When the user starts a side chat on the same model
    Then the side chat inherits the parent's history without showing a same-model context handoff row

  # Upstream #31360: selecting a side chat again left keyboard focus outside its draft.
  @backlog @desktop @priority-high
  Scenario: Selecting an existing side chat puts typing in its draft
    Given the user has switched away from a side chat
    When the user returns to that chat, selects it again and types
    Then the text goes into that side chat's draft

  # Upstream #32117: right panel shortcuts work while a side chat has focus.
  @backlog @desktop @priority-high
  Scenario: Panel shortcuts still work from a side chat
    Given the user is writing in a side chat
    When the user invokes the shortcut to close or toggle the side panel
    Then the panel closes

  # Upstream #31931: Shift+F6 moves from a side chat back to the main chat.
  @backlog @desktop @priority-high
  Scenario: Reverse focus traversal returns from a side chat
    Given the user moved focus from the main chat into a side chat
    When the user cycles backwards with Shift+F6
    Then focus reaches the main chat again

  # Upstream #36932: while a turn was running, typing a /btw or /side draft still showed the
  # steer or queue icon on the submit button instead of the normal send arrow.
  @backlog-desktop @backlog-mobile @shared @desktop @mobile @priority-low
  Scenario: Side-chat drafts with /btw or /side show the send arrow while a turn runs
    Given a thread is currently running a turn with either Steer or Queue mode selected
    When the user types a draft starting with "/btw " or "/side "
    Then the submit button shows the normal send arrow rather than the steer or queue icon

  # Upstream #37228: a queued message edited into /btw was saved, and later sent, as a message of the main thread.
  @backlog @desktop @mobile
  Scenario Outline: A queued message cannot be edited into a side chat question
    Given "Can you explain this part?" is queued in a thread at work
    When the user edits it to "<command> Can you explain this part?" and saves
    Then the user is told the queued message was not updated
    And the edited text stays in the composer
    And the queued message still reads "Can you explain this part?"

    Examples:
      | command |
      | /btw    |
      | /side   |
