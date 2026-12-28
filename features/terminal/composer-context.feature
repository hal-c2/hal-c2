# Sources:
#   https://github.com/pingdotgg/t3code/pull/24773
#   https://github.com/pingdotgg/t3code/pull/24251
#   https://github.com/pingdotgg/t3code/pull/29804
#   https://github.com/pingdotgg/t3code/pull/27843
#   docs/user/composer.md (terminal excerpts as context chips)
#   apps/web/src/lib/terminalContext.ts (normalizeTerminalContextSelection, formatTerminalContextLabel, expired contexts)
#   apps/web/src/components/ThreadTerminalDrawer.tsx (terminalSelectionMenuItems, terminalContextMenuItems)
#   apps/web/src/composerDraftStore.ts (terminalContexts on drafts, legacy placeholder migration)
#   apps/web/src/components/ChatView.tsx, ChatView.logic.ts (buildExpiredTerminalContextToastCopy: expired excerpts at send)
#   packages/qml/HalC2/Bricks/Composer.qml (terminal selection chips, composer.terminalContext.remove)
#   packages/qml/HalC2/Bricks/TerminalSplits.qml (the terminal menu's Add to chat)
#   apps/desktop-qt/src/native/ComposerController.cpp (addTerminalContext, withTerminalContexts)
#   apps/tui/src/features.backlog.test.ts (terminal-session-actions, composer context chips)
#   Cross-domain: composer/context-references.feature owns how chips sit inside the prompt and
#   reach the provider; this file owns getting terminal output into the draft.
#   https://github.com/pingdotgg/t3code/pull/36117
#   https://github.com/pingdotgg/t3code/pull/24112

Feature: Adding terminal output to a message
  The user can hand the agent a piece of terminal output. The excerpt travels with the draft
  and names the terminal and lines it came from.

  @desktop
  Scenario: The user adds selected terminal output to the draft
    Given "Terminal 1" shows a failing test on lines 3 to 5
    When the user selects those lines and adds them to the chat
    Then the draft gains an excerpt labelled "Terminal 1 lines 3-5"
    And the excerpt holds the selected text

  @desktop
  Scenario: A one-line selection names a single line
    When the user adds line 7 of "Terminal 2" to the chat
    Then the draft gains an excerpt labelled "Terminal 2 line 7"

  # Upstream #29804: a terminal selection over the 64,000 character limit made the message fail
  # to send. The marker counts within the 64,000.
  @desktop @tui
  Scenario: A very large terminal selection is cut so the message still sends
    Given the user added 90,000 characters of a build log from "Terminal 1" to the chat
    When the user sends the message
    Then the message is sent with the first 64,000 characters of the selection followed by a truncated marker
    And the cut does not split a character in two

  # Upstream #27843: an excerpt whose last line came before its first sent lines taken from the end
  # of the terminal, numbered as if they were the excerpt.
  @backlog @desktop @tui @priority-low
  Scenario: An excerpt whose lines run backwards sends no lines
    Given the draft holds an excerpt of "Terminal 1" that ends on line 3 and starts on line 5
    When the user sends the message
    Then the agent is told about "Terminal 1" with no lines from it

  @desktop
  Scenario: Selecting only blank lines adds nothing
    When the user selects blank lines in the terminal and adds them to the chat
    Then the draft gains no excerpt

  @desktop
  Scenario: Adding to chat is not offered where there is no draft to add to
    Given the terminal is shown somewhere without a message draft
    When the user selects terminal output
    Then the user is offered to copy it but not to add it to the chat

  @desktop
  Scenario: The terminal's menu offers selection actions only once something is selected
    Given nothing is selected in the terminal
    When the user opens the terminal's menu
    Then adding to chat and copying are unavailable
    And pasting is available

  @desktop
  Scenario: The draft lists its terminal excerpts
    Given the draft holds an excerpt from "Terminal 1" lines 3 to 5
    Then the composer shows that excerpt with its terminal and lines

  @desktop
  Scenario: The user removes a terminal excerpt from the draft
    Given the draft holds an excerpt from "Terminal 1" lines 3 to 5
    When the user removes that excerpt
    Then the draft no longer holds it
    And the rest of the draft is unchanged

  @desktop
  Scenario: An excerpt whose text is gone is dropped when the message is sent
    Given a restored draft holds a terminal excerpt with no text left
    When the user sends the message
    Then the empty excerpt is not sent

  @desktop
  Scenario Outline: The user is told when expired terminal excerpts are left out of a message
    Given the draft reads "Why did this fail?" and holds <count> whose text is gone
    When the user sends the message
    Then the message is sent without them
    And the user sees a "warning" toast "<title>" saying "<description>"

    Examples:
      | count                 | title                                          | description                                            |
      | one terminal excerpt  | Expired terminal context omitted from message  | Re-add it if you want that terminal output included.   |
      | two terminal excerpts | Expired terminal contexts omitted from message | Re-add them if you want that terminal output included. |

  @desktop
  Scenario: A draft holding only expired terminal excerpts is not sent
    Given the draft holds nothing but a terminal excerpt whose text is gone
    When the user sends the message
    Then nothing is sent and the draft is kept
    And the user sees a "warning" toast "Expired terminal context won't be sent" saying "Remove it or re-add it to include terminal output."

  # Upstream #24251: with several expired excerpts the toasts said "it". This replaces the
  # two-excerpt description of the passing outline above.
  @desktop @priority-low
  Scenario Outline: Toasts about several expired terminal excerpts say "them"
    Given the draft <draft> and holds two terminal excerpts whose text is gone
    When the user sends the message
    Then the user sees a "warning" toast "<title>" saying "<description>"

    Examples:
      | draft                      | title                                          | description                                            |
      | reads "Why did this fail?" | Expired terminal contexts omitted from message | Re-add them if you want that terminal output included. |
      | is otherwise empty         | Expired terminal contexts won't be sent        | Remove them or re-add them to include terminal output. |

  # This is the web's draft format. The desktop's drafts never held placeholders and the
  # WebEngine's storage is deliberately not migrated.
  @dropped @desktop
  Scenario: Drafts saved by older versions keep their terminal excerpts
    Given a draft saved before excerpts were inline links
    When the user opens that draft
    Then each excerpt appears where its placeholder was
    And leftover placeholders disappear

  @tui
  Scenario: The user adds terminal output to the prompt in the terminal client
    Given the terminal client shows a thread's terminal with output
    When the user adds the selected output to the prompt
    Then the prompt gains a removable excerpt naming the terminal

  @mobile
  Scenario: The user adds terminal output to a message on the phone
    Given the phone shows a thread's terminal
    When the user selects output and adds it to the message
    Then the draft gains an excerpt naming the terminal and lines

  # Upstream #24773: choosing Add to chat while a question card was open silently edited the hidden draft.
  @backlog @desktop
  Scenario: Adding terminal output to chat is refused while a question is open
    Given a pending question is open in the thread
    When the user selects terminal output and chooses "Add to chat"
    Then the hidden draft is not modified
    And an informational notice explains that the open question must be answered or dismissed first

  # Upstream #36117: using "Add to chat" from the terminal while editing a queued message
  # dropped the excerpt into the main composer instead of the queued message being edited.
  @backlog-desktop @backlog-mobile @shared
  Scenario: Terminal Add to chat inserts into a queued message currently being edited
    Given the user is editing a queued message in the thread composer
    When the user selects output in the terminal and chooses "Add to chat"
    Then the terminal excerpt is inserted into the queued message being edited

  # Upstream #24112: finishing a left-button text selection in the terminal automatically popped open a menu and stole focus.
  @backlog @desktop
  Scenario: Finishing a terminal text selection does not automatically open a menu
    Given the user is selecting text in the terminal with the primary mouse button
    When the user releases the mouse button to finish the selection
    Then no selection menu opens automatically and terminal focus is not stolen
    And explicit right-click menu actions remain available for the selection
