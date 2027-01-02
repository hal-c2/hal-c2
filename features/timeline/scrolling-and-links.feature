# Sources:
#   https://github.com/pingdotgg/t3code/pull/39142
#   https://github.com/pingdotgg/t3code/pull/39130
#   https://github.com/pingdotgg/t3code/pull/38250
#   https://github.com/pingdotgg/t3code/pull/38963
#   https://github.com/pingdotgg/t3code/pull/37131
#   https://github.com/pingdotgg/t3code/pull/37559
#   https://github.com/pingdotgg/t3code/pull/30084
#   https://github.com/pingdotgg/t3code/pull/37813
#   https://github.com/pingdotgg/t3code/pull/37797
#   https://github.com/pingdotgg/t3code/pull/29711
#   https://github.com/pingdotgg/t3code/pull/27209
#   https://github.com/pingdotgg/t3code/pull/33036
#   https://github.com/pingdotgg/t3code/pull/32334
#   https://github.com/pingdotgg/t3code/pull/24045
#   https://github.com/pingdotgg/t3code/pull/28469
#   https://github.com/pingdotgg/t3code/pull/36364
#   https://github.com/pingdotgg/t3code/pull/36858
#   https://github.com/pingdotgg/t3code/pull/23486
#   https://github.com/pingdotgg/t3code/pull/32830
#   https://github.com/pingdotgg/t3code/pull/30709
#   https://github.com/pingdotgg/t3code/pull/24417
#   https://github.com/pingdotgg/t3code/pull/29245
#   https://github.com/pingdotgg/t3code/pull/19201
#   https://github.com/pingdotgg/t3code/pull/16191
#   https://github.com/pingdotgg/t3code/pull/17065
#   https://github.com/pingdotgg/t3code/pull/24622
#   https://github.com/pingdotgg/t3code/pull/19627
#   https://github.com/pingdotgg/t3code/pull/18423
#   https://github.com/pingdotgg/t3code/pull/19663
#   https://github.com/pingdotgg/t3code/pull/16015
#   https://github.com/pingdotgg/t3code/pull/15818
#   https://github.com/pingdotgg/t3code/pull/16014
#   https://github.com/pingdotgg/t3code/pull/21505
#   https://github.com/pingdotgg/t3code/pull/21560
#   https://github.com/pingdotgg/t3code/pull/16748
#   https://github.com/pingdotgg/t3code/pull/18238
#   https://github.com/pingdotgg/t3code/pull/17713
#   https://github.com/pingdotgg/t3code/pull/17348
#   https://github.com/pingdotgg/t3code/pull/17652
#   https://github.com/pingdotgg/t3code/pull/17954
#   https://github.com/pingdotgg/t3code/pull/15703
#   https://github.com/pingdotgg/t3code/pull/17017
#   docs/internals/assistant-citations.md
#   https://github.com/pingdotgg/t3code/pull/13530 (a running thread opens at its latest output)
#   apps/web/src/components/ChatView.tsx (Scroll to end, stream does not pull the view back)
#   apps/web/src/components/chat/MessagesTimeline.tsx (Jump to message, Previous turn, Next turn, Load earlier turns)
#   apps/web/src/components/chat/MessagesTimeline.logic.ts
#   apps/web/src/components/ChatMarkdown.tsx (file links, Copy as Markdown, Copy as CSV, code block copy and wrap)
#   apps/web/src/components/chat/externalLinkContextMenu.ts (Open in integrated browser, Open in system browser, Copy Link)
#   apps/web/src/components/chat/AssistantSelectionToolbar.tsx (Cite selection in composer, Selection is too long to cite)
#   apps/web/src/lib/selectionActions.ts, apps/web/src/lib/assistantTextSelection.ts (when the cite action opens, what a quote holds, finding a quote again)
#   apps/web/src/components/chat/AssistantCitationChip.tsx
#   apps/web/src/components/chat/AssistantCitationSource.tsx (Could not open the cited response, The quoted text has changed)
#   apps/web/src/components/chat/AssistantCitationCommentEditor.tsx
#   apps/web/src/components/chat/useAssistantCitationTarget.ts (loading earlier turns for a citation, giving up, cancelling the positioning)
#   apps/web/src/components/chat/timelineScrollAnchoring.ts (remembered positions, framing a new turn)
#   apps/web/src/components/chat/timelineScrollTarget.ts
#   apps/web/src/components/chat/pageScrollController.ts (page keys, held-key acceleration, nested scrolling)
#   apps/web/src/components/chat/timelineMinimapItems.ts (the turn index and its preview)
#   apps/tui/src/timelineLinks.ts (bare URLs become terminal hyperlinks)
#   apps/tui/src/components/MessagesTimeline.tsx (windowing, earlier and newer entries, sticks to the bottom)
#   packages/qml/HalC2/Bricks/js/markdown.js (bare web addresses become links outside code)
#   packages/qml/HalC2/Bricks/Markdown.qml (Cite on a selection of a reply)
#   apps/desktop-qt/tests/native/features/MarkdownSteps.cpp
#   apps/server-ex/lib/hal_c2/web/socket.ex (thread stream subscriptions, merged bursts, resync from offset)
#   apps/server-ex/lib/hal_c2/streams/view.ex (a window over a thread's newest runs, `more` and `page`)
#   apps/desktop-qt/src/native/TimelineModel.cpp (windowItems, hasEarlier, loadEarlier)
#   packages/qml/HalC2/Bricks/Timeline.qml (earlier turns load at the top, another thread opens at its end)
#   apps/mobile/src/features/threads/ThreadFeed.tsx (load earlier activity control and its error)
#   https://github.com/pingdotgg/t3code/pull/15059
#   https://github.com/pingdotgg/t3code/pull/25371
#   https://github.com/pingdotgg/t3code/pull/26239
#   https://github.com/pingdotgg/t3code/pull/26240
#   https://github.com/pingdotgg/t3code/pull/26485
#   https://github.com/pingdotgg/t3code/pull/25754
#   https://github.com/pingdotgg/t3code/pull/27131
#   https://github.com/pingdotgg/t3code/pull/30367
#   https://github.com/pingdotgg/t3code/pull/26806
#   https://github.com/pingdotgg/t3code/pull/33262
#   https://github.com/pingdotgg/t3code/pull/33038
#   https://github.com/pingdotgg/t3code/pull/34003
#   https://github.com/pingdotgg/t3code/pull/30768
#   https://github.com/pingdotgg/t3code/pull/34657
#   https://github.com/pingdotgg/t3code/pull/34899
#   https://github.com/pingdotgg/t3code/pull/35074
#   https://github.com/pingdotgg/t3code/pull/35405

Feature: Moving through a thread and following links
  A long thread stays easy to read while the agent writes. The view follows new output
  until the user scrolls away, and links, files and quoted replies lead where they point.

  Background:
    Given a connected environment with the project "shop"
    And the user is looking at a long thread in "shop"

  # TUI: apps/tui/qml/HalC2/Tui/Timeline.qml
  @shared @priority-high
  Scenario: The view follows new output while the user is at the end
    Given the user is at the end of the thread
    When the agent writes more of its reply
    Then the new text stays in view

  @shared @priority-high
  Scenario: The end of the thread holds still while nothing new is written
    Given the user is at the end of the thread
    And a reply with a table sits just above the end
    When nothing new is written
    Then the view does not move

  @shared @priority-high
  Scenario: Scrolling away stops the view from following
    Given the agent is writing its reply
    When the user scrolls up to an earlier message
    Then the view stays on that message while the reply grows
    And the user is offered a way to scroll to the end

  # Upstream #17065: scrolling over an inline HTML page moved the thread without the view noticing,
  # so following snapped it back to the end.
  @shared @backlog @priority-low
  Scenario: Scrolling up over an inline HTML page stops the view from following
    Given the agent is writing its reply below an inline HTML page
    When the user scrolls up with the pointer over the page
    Then the view stays where the user scrolled while the reply grows

  @shared @priority-high
  Scenario: The user returns to the end of the thread
    Given the user has scrolled away from the end while the agent writes
    When the user scrolls to the end
    Then the latest output is shown
    And the view follows new output again

  # The terminal windows a long thread to its newest 80 rows; the window slides as rows stream in.
  @tui @priority-high
  Scenario: A long thread streaming new rows does not move the row being read
    Given the user is reading a row in a thread of more than 80 rows
    When the agent streams more rows into the thread
    Then the row being read stays where it was

  @tui @priority-high
  Scenario: Scroll to end returns from an older window of a long thread
    Given the user has paged back to an older window of a long thread
    When the user presses Ctrl+End
    Then the newest rows are shown at the end
    And "Scroll to end" is no longer offered

  # A line once took eight of the terminal's 65,000 text buffers, so a reply broke off after some
  # 8,000 lines and every line slowed each frame.
  @tui @priority-high
  Scenario: A very long reply is read from its last line to its first
    Given the agent has answered with 20000 lines
    When the thread is shown
    Then the reply's last line is on screen
    When the user goes to the start of the thread
    Then the reply's first line is on screen

  @tui @priority-high
  Scenario: A very long reply that grows does not move the line being read
    Given the agent is writing a reply that has 20000 lines so far
    When the user scrolls up to an earlier message
    Then the view stays on that message while the reply grows

  @tui @priority-high
  Scenario: A thread whose rows mount over several turns still opens at its end
    When the user opens another thread whose rows arrive in two turns
    Then the other thread shows its latest output

  # Upstream #19663: a long thread opened from an empty or loading pane stopped well above its end.
  @shared @priority-high
  Scenario: Another thread opens at its end however far the last was scrolled
    Given the user has scrolled away from the end of the thread
    When the user opens another thread
    Then the other thread shows its latest output
    And the composer is not resting

  # Upstream #37131: the earlier-messages row and the return to the end flashed while a thread was laid out.
  # Upstream #37559: a long thread appeared partway up on the phone and jumped to its end a moment later.
  @backlog @mobile
  Scenario: A thread opened on the phone first appears already at its end
    Given "Long thread" has hundreds of tall messages
    When the user switches to "Long thread" on the phone
    Then the first messages the user sees are the newest ones, and they do not move afterwards
    And neither loading earlier messages nor returning to the end is offered while the thread is being laid out
    And the thread is shown within a second even when laying it out takes longer

  # Upstream #24622: a tall reply that arrived while the user was away left the switched thread,
  # and "Scroll to end", hundreds of pixels short of the end.
  @shared @priority-high
  Scenario Outline: <action> lands on the real end of a thread with a tall new reply
    Given "Fix checkout" got a long reply while the user was in another thread
    When <action>
    Then the end of the reply is in view, with no "Scroll to end" left to press

    Examples:
      | action                                               |
      | the user switches to "Fix checkout"                  |
      | the user presses "Scroll to end" in "Fix checkout"   |

  # Upstream #13530: a running thread's placeholder row used to count as content, so its list opened at the start.
  @shared @priority-high
  Scenario: A running thread opens at its latest output while its messages are still loading
    Given the user opens a thread whose agent is still working
    When the thread's messages arrive
    Then the view shows the latest output at the end, not the start of the thread

  # Upstream #21560: switching threads never shows the previous thread's messages.
  @shared @priority-high
  Scenario: Switching threads shows only the chosen thread's messages
    Given the user is reading "Tax fix"
    When the user switches to "Docs" while its messages are still loading
    Then no message of "Tax fix" is shown under "Docs"

  @desktop @backlog @priority-high
  Scenario: A thread opens where the user left it
    Given the user read an earlier message of the thread "Cart totals" and left it there
    And the user had opened one folded turn's work
    When the user comes back to "Cart totals"
    Then the same message is at the same place in the view
    And the work the user had opened is still open

  @desktop @priority-high
  Scenario: A thread the user left at its end opens following new output
    Given the user left the thread "Cart totals" at its end
    When the user comes back to "Cart totals" after the agent wrote more
    Then the view shows the latest output
    And the view follows new output

  # Upstream #38963: a thread that finished while the user was away slid through the new work when it opened.
  @backlog @shared
  Scenario: A thread that finished while the user was away opens at its end without sliding
    Given the user left the thread "Cart totals" while its agent was working
    And the agent wrote more and finished before the user came back
    When the user opens "Cart totals"
    Then the view is at the end of the finished work at once
    And it does not scroll through the new work on the way there

  # Upstream #17348. Following a fast reply can leave the view a moment behind the end;
  # that lag is not the user scrolling away.
  @desktop @priority-high
  Scenario Outline: A thread following a fast reply still follows after the user <leaves>
    Given the agent is writing a long reply quickly in "Cart totals" and the view is following it
    When the user <leaves> and comes back to "Cart totals"
    Then the view shows the latest output
    And the view follows new output

    Examples:
      | leaves                       |
      | opens Settings               |
      | switches to another thread   |

  @desktop @backlog
  Scenario: Only the most recent threads are remembered
    Given the user has left more than 100 threads partway through
    When the user comes back to the one left longest ago
    Then it opens at its end
    And the 100 threads left most recently still open where they were left

  @desktop @backlog
  Scenario: A message the user just sent is framed at the top of the view
    Given the user is looking at the end of a long thread
    When the user sends "also update the changelog"
    Then the sent message is placed near the top of the view
    And the agent's reply grows beneath it without the view jumping

  @desktop @backlog
  Scenario: The framed turn gives way to following once the agent starts working
    Given the user sent a message and it is framed at the top of the view
    When the agent starts running tool calls
    Then the view moves to the end and follows the new output

  # Upstream #37797: a follow-up in a short thread dropped the whole conversation down to the composer.
  @mobile @backlog
  Scenario: A follow-up in a conversation shorter than the screen leaves it where it is
    Given a new thread on the phone whose first message and reply do not fill the screen
    When the user sends a follow-up
    Then the first message stays at the top of the screen
    And the follow-up appears under the reply

  @shared @priority-high
  Scenario: A long thread opens as its newest turns
    Given the thread has more turns than a client loads at once
    When the user opens it again
    Then the client asks its MC for the newest turns only
    And only those turns are sent and shown

  # TUI: apps/tui/qml/HalC2/Tui/Timeline.qml
  @shared @priority-high
  Scenario: Earlier turns load when the user reaches the top
    Given the thread has more turns than are loaded
    When the user loads earlier turns
    Then the user sees that earlier turns are loading
    And the earlier turns appear above without moving the message being read

  @shared @priority-high
  Scenario: A thread that does not fill the view loads earlier turns by itself
    Given the thread has more turns than are loaded
    When what is loaded leaves room in the view
    Then the earlier turns are loaded without the user scrolling

  # Upstream #26240: long tool histories filled the first window before the latest user message,
  # so that prompt was missing. The latest user message is always loaded, large finished work
  # groups load when expanded, and loading earlier pages on until it reaches a user message.
  @backlog-desktop @backlog-mobile @mc @shared @priority-high
  Scenario: A thread whose last turn ran many tools opens with the user's last message
    Given the last turn of "Fix login" ran 600 tool calls after the user's message
    When the user opens "Fix login"
    Then the user's last message is shown
    And the turn's work is shown folded, with up to 150 of its items loaded

  # Upstream #26240
  @backlog-desktop @backlog-mobile @shared
  Scenario: A large folded work group loads its items when it is expanded
    Given a finished turn of "Fix login" holds more work items than were loaded
    When the user expands its work
    Then the user sees that its items are loading
    And its items are shown once they arrive
    And a failed load can be retried

  # Upstream #26240
  @backlog-desktop @backlog-mobile @shared
  Scenario: Loading earlier turns goes on until it reaches a user message
    Given the turns loaded in "Fix login" start in the middle of a long run of tool calls
    When the user loads earlier turns once
    Then earlier history keeps loading, a bounded page at a time, until the user message that started the run

  # Upstream #25754: on a remote connection, loading older history held up Send and Stop.
  @backlog-desktop @backlog-mobile @shared
  Scenario: Send and Stop do not wait for earlier turns to load
    Given the user is loading earlier turns of "Fix login" over a slow connection
    When the user stops the running turn and sends "try again"
    Then the stop and the message reach the MC without waiting for the earlier turns

  @backlog @mobile
  Scenario: Earlier turns that fail to load say why and can be asked for again
    Given the thread has more turns than are loaded
    When the user loads earlier turns and the MC refuses
    Then the user is told why the earlier turns could not be loaded
    And the user can ask for the earlier turns again

  @mobile
  Scenario: Nothing is offered once every turn is loaded
    Given every turn of the thread is loaded
    Then no way to load earlier turns is offered

  @shared
  Scenario: The keyboard pages through the conversation
    Given a long thread with the keyboard on it
    When the user presses Page Up, Home, Page Down and End
    Then the view scrolls a page up, to the start, a page down and to the end
    And the view follows new output again once it is at the end

  @shared
  Scenario: Home on a partly loaded thread brings the thread's first message into view
    Given a long thread with earlier turns not loaded yet
    When the user presses Home
    Then the earlier turns are loaded
    And the thread's first message is in view
    And End still returns to the end

  @shared
  Scenario: Home while earlier turns are loading still goes to the thread's first message
    Given a long thread with earlier turns not loaded yet
    When the user asks for earlier turns and presses Home before they arrive
    Then the earlier turns are loaded
    And the thread's first message is in view

  @shared
  Scenario: Home stops asking for earlier turns the MC refuses
    Given a long thread with earlier turns not loaded yet
    When the user presses Home and the MC refuses the earlier turns
    Then the earlier turns were asked for once
    And the user is told why they could not be loaded
    And the view has not moved

  @shared
  Scenario: Another scroll cancels a Home that is still loading
    Given a long thread with earlier turns not loaded yet
    When the user presses Home and then End before the earlier turns arrive
    Then the view stays at the end once the earlier turns arrive

  @shared
  Scenario: Page Up and Page Down from the composer scroll the conversation
    Given the user is typing a short message in the composer
    When the user presses Page Up
    Then the conversation scrolls a page up
    And the composer keeps the keyboard

  @shared
  Scenario: The scroll-to-end control is a button
    Given the user has scrolled away from the end
    Then "Scroll to end" is a raised button the keyboard reaches
    And pressing it with the keyboard returns to the end

  # Upstream #16015: on the phone, Scroll to end and the scroll after sending glided with Reduce
  # Motion on; they now jump.
  # Upstream #16014: on the desktop, Scroll to end, page keys, turn index jumps and the scroll after
  # sending glided with reduced motion; they now jump.
  @backlog @shared @priority-low
  Scenario Outline: Jumps through the conversation do not glide with reduced motion
    Given the operating system asks for reduced motion
    And the user has scrolled away from the end
    When the user <does>
    Then the conversation jumps there without gliding

    Examples:
      | does                                |
      | presses Scroll to end               |
      | sends a message                     |
      | presses Page Down from the composer |
      | picks a turn from the turn index    |

  @desktop @backlog
  Scenario: The user jumps between turns
    Given the thread has ten turns
    When the user jumps to the third message
    Then the third message is shown
    When the user moves to the next turn
    Then the fourth turn is shown
    When the user moves to the previous turn
    Then the third turn is shown

  @desktop @backlog @priority-low
  Scenario: Pointing at the turn index previews the turn
    Given the thread has ten turns
    When the user points at the index of the fourth turn
    Then the fourth turn's message is previewed on one line
    And the start of that turn's final reply is previewed beneath it
    When the user chooses it
    Then the fourth turn is shown

  # Upstream #38250: a turn that began with a quote or a file was previewed by the link behind it.
  @desktop @backlog @priority-low
  Scenario: The turn index previews a quote by its words and a file by its name
    Given the fourth turn's message quotes "The cache misses on a cold start." and then references "README.md"
    When the user points at the index of the fourth turn
    Then the preview reads "The cache misses on a cold start." and "README.md" and shows no link address
    And a screen reader hears the same words

  # Upstream #16191: the turn index lit turns far off screen from positions it had measured earlier.
  @desktop @backlog @priority-low
  Scenario: The turn index marks only the turns on screen
    Given the thread has ten turns
    And the third and fourth turns are on screen
    Then the turn index marks the third and fourth turns and no other
    And moving to the next turn shows the fifth

  # Upstream #30084: in the middle of a long reply the turn index marked no turn at all.
  @desktop @backlog @priority-low
  Scenario: The turn index keeps a turn marked while its long reply is read
    Given the agent's reply in the third of ten turns is many screens long
    When the user scrolls to the middle of that reply
    Then the turn index marks the third turn
    And the last turn stays marked down to the end of the thread

  # Upstream #26806: on a touch screen the turn index hid even when the conversation left it room.
  @desktop @mobile @backlog @priority-low
  Scenario Outline: The turn index stays shown on a touch screen that has room for it
    Given the thread has ten turns
    And the conversation leaves <room> beside it for the turn index
    When the user switches from a mouse to touch
    Then the turn index <shown>

    Examples:
      | room            | shown                                        |
      | room            | stays shown                                  |
      | too little room | shows only while it is pointed at or focused |

  @desktop @backlog
  Scenario: The turn index can be driven from the keyboard
    Given the thread has ten turns
    And the user focused the turn index
    When the user presses Down twice and then Enter
    Then the third turn is shown

  # Upstream #17652: the turn index lies over the conversation.
  @desktop @backlog @priority-low
  Scenario: Scrolling over the turn index scrolls the conversation
    Given the thread has ten turns
    And the user is pointing at the turn index with a turn previewed
    When the user scrolls up with the wheel
    Then the conversation scrolls up by as much as it would anywhere else
    And the view stops following new output

  @desktop @backlog @priority-low
  Scenario: Selecting text keeps going under the turn index
    Given the thread has ten turns
    When the user starts selecting a message's text and drags onto the turn index
    Then the selection follows the text under the pointer
    And no turn is previewed until the button is released
    But a drag that starts on the turn index still moves through the turns

  @desktop @backlog
  Scenario: A thread with a single turn has no turn index
    Given the thread has one turn
    Then the view offers no turn index

  @desktop @backlog
  Scenario: Page keys scroll the timeline by a page
    Given the thread is longer than the view
    When the user presses Page Down
    Then the view scrolls down by almost one page
    When the user presses Page Up
    Then the view scrolls back up by almost one page

  @desktop @backlog @priority-low
  Scenario: Holding a page key scrolls faster the longer it is held
    Given the thread is longer than the view
    When the user holds Page Down for half a second
    Then the view scrolls faster than for a single press
    And it never scrolls faster than twice the pace of a single press

  @desktop @backlog
  Scenario Outline: Page keys leave the timeline alone when something else is using them
    Given the thread is longer than the view
    And <situation>
    When the user presses <keys>
    Then the thread does not scroll

    Examples:
      | situation                                                  | keys                    |
      | the user is typing a long prompt that can scroll itself    | Page Down               |
      | the user is composing text with an input method            | Page Down               |
      | the user holds a modifier key                              | Shift and Page Down     |

  @desktop @backlog @priority-low
  Scenario: A scrollable block inside a reply keeps the scroll until it has no more to give
    Given the agent's reply has a code block that scrolls sideways or vertically
    When the user scrolls over the code block
    Then the code block scrolls
    When the code block cannot scroll any further in that direction
    Then the thread scrolls instead

  # TUI: implemented in apps/tui/src/timelineLinks.ts
  @shared
  Scenario: A bare web address in a message can be opened
    When the agent writes "see https://example.com/docs"
    Then "https://example.com/docs" can be opened as a link
    And web addresses inside code are left as text

  # A plain click selects text, so copying an address or a path never opens it by accident.
  # A finger has no Ctrl, so a tap on a phone still opens it.
  @desktop
  Scenario Outline: A link in a reply opens only on a Ctrl-click
    Given the agent's reply links to "<link>"
    When the user clicks the link <how>
    Then <result>

    Examples:
      | link                     | how                                | result                                      |
      | https://example.com/docs | without holding Ctrl               | nothing is opened                           |
      | https://example.com/docs | holding Ctrl (Cmd on macOS)        | "https://example.com/docs" is opened        |
      | src/cart.ts              | without holding Ctrl               | nothing is opened                           |
      | src/cart.ts              | holding Ctrl (Cmd on macOS)        | "src/cart.ts" is opened                     |

  # Upstream #18238: an Option-click is a browser's "download this link", and opened a Save
  # dialog instead of the system browser, so link routers never saw the address.
  @desktop @backlog @priority-low
  Scenario: A link followed with Alt (Option on macOS) also held opens in the system browser
    Given the user's links open in the system browser
    And the agent's reply links to "https://example.com/docs"
    When the user follows the link holding Alt (Option on macOS) as well
    Then "https://example.com/docs" opens in the system browser
    And no dialog offers to save the page

  # Upstream #23486: a reply's cursor:// or vscode:// file link did nothing when clicked.
  @desktop @backlog @priority-low
  Scenario Outline: An editor link in a reply opens in that editor
    Given the agent's reply links to "<link>"
    When the user Ctrl-clicks the link (Cmd on macOS)
    Then the system opens "<link>" in the editor that handles it

    Examples:
      | link                                          |
      | cursor://file/Users/me/repo/file.md:186       |
      | vscode://file/Users/me/repo/file.md:186       |

  @desktop
  Scenario Outline: A link's menu in a reply opens or copies it
    Given "src/cart.ts" has 40 lines
    And the agent's reply links to "<link>"
    When the user opens the menu on the link
    Then the menu offers "<open>" and "<copy>"
    When the user chooses "<copy>" from the link's menu
    Then "<copied>" is on the clipboard
    When the user opens the menu on the link
    And the user chooses "<open>" from the link's menu
    Then <opened>

    Examples:
      | link                     | open      | copy      | copied                   | opened                                                  |
      | https://example.com/docs | Open link | Copy link | https://example.com/docs | "https://example.com/docs" opens in the system browser  |
      | src/cart.ts:12:3         | Open file | Copy path | src/cart.ts              | the Files tab shows "src/cart.ts" at line 12            |

  @desktop @backlog @priority-low
  Scenario Outline: The user chooses where a web link opens
    Given the agent's reply links to "https://example.com/docs"
    When the user chooses to <choice>
    Then <result>

    Examples:
      | choice                        | result                                         |
      | open it in the app            | the page opens in the thread's browser         |
      | open it in the system browser | the page opens in the system browser           |
      | copy the link                 | "https://example.com/docs" is on the clipboard |

  @desktop @backlog
  Scenario Outline: A file mentioned by the agent can be followed
    Given the agent's reply links to the file "src/cart.ts"
    When the user chooses to <choice>
    Then <result>

    Examples:
      | choice                 | result                                   |
      | open it in the editor  | "src/cart.ts" opens in the user's editor |
      | copy its full path     | the absolute path is on the clipboard    |

  # Upstream #39130: a link that took long to find its file opened over what the user had opened since.
  @backlog @desktop
  Scenario: A slow file link does not replace a file the user opened after it
    Given the user followed a file link in a reply and its file is still being looked for
    When the user opens "picker-note.txt" from the file search
    And the linked file is found
    Then "picker-note.txt" is still the file in view

  # Upstream #39142: a file found through two overlapping projects counted as two files.
  @backlog @shared
  Scenario: A file link finds a file that two overlapping projects both hold
    Given the projects "reports" and "reports/docs" both hold the file "reports/docs/handoff.txt"
    And a reply in a thread of "planning" links to "handoff.txt"
    When the user follows the link
    Then "reports/docs/handoff.txt" opens

  # Upstream #19201: a Windows path the agent wrote with forward slashes was copied that way,
  # which Windows file dialogs refuse.
  @backlog @shared @mobile @priority-low
  Scenario Outline: A copied file path uses the separators of the machine that holds the file
    Given the thread's MC runs on <host>
    And the agent's reply links to the file "<link>"
    When the user copies its full path
    Then "<copied>" is on the clipboard

    Examples:
      | host    | link                      | copied                    |
      | Windows | C:/Users/ana/shop/cart.ts | C:\Users\ana\shop\cart.ts |
      | Linux   | /home/ana/shop/cart.ts    | /home/ana/shop/cart.ts    |

  # Upstream #19627: home-relative file links match a Windows home folder in any case.
  @backlog @shared @priority-low
  Scenario: A home-relative file link resolves on Windows whatever the folder's case
    Given the MC runs on Windows in "C:\users\ana\shop"
    And the agent's reply links to "~/shop/notes.md:3"
    When the user follows the link
    Then "notes.md" opens at line 3

  # Upstream #29245: a Linux link to "a\b.txt" opened the different file "a/b.txt", because every
  # backslash was taken for a separator.
  @backlog @shared @priority-low
  Scenario: On Linux a file link with a backslash in its name opens that file
    Given the MC runs on Linux and "shop" holds both "a\b.txt" and "a/b.txt"
    And the agent's reply links to "a\b.txt"
    When the user follows the link
    Then "a\b.txt" opens, not "a/b.txt"

  # TUI: no pointer selection in the conversation; "Quote part of a reply in the prompt…" picks the reply and the sentence.
  @shared
  Scenario: The user cites part of a reply in the next message
    When the user selects a sentence in the agent's reply and cites it
    Then the composer holds a citation of that sentence
    And the user can add a comment to the citation

  # Upstream #30367: a quote of 64 characters or more could end its chip in half of an emoji, also
  # in the label read to screen readers and searched by find.
  @backlog @desktop @priority-low
  Scenario: A long citation's chip is cut before an emoji, not through it
    Given the user's message cites 80 characters of a reply with an emoji at the 64th
    When the message is shown
    Then the citation's chip is cut before the emoji and ends in "…"

  # Upstream #27131: with an open file being searched, selecting reply text and citing it lost the
  # selection, because the file kept moving the caret back to its matches.
  @backlog @desktop
  Scenario: A reply can be cited while an open file is being searched
    Given the user has an open file searched with matches showing
    When the user selects a sentence in the agent's reply and cites it
    Then the composer holds a citation of that sentence
    And the selection in the reply is kept until the citation is made

  @shared @backlog-desktop @backlog-mobile
  Scenario Outline: Following a citation to its source
    Given the user's message cites a sentence from an earlier reply
    And the cited reply <state>
    When the user follows the citation
    Then <result>

    Examples:
      | state                      | result                                                                       |
      | is unchanged               | the earlier reply is shown with the sentence highlighted                     |
      | has been edited            | the earlier reply is shown with "The quoted text has changed"                |
      | is no longer in the thread | the quote is still readable and "Could not open the cited response" is shown |

  # Upstream #25371: a citation to a reply older than the loaded history loads history until it finds it.
  @shared @backlog-desktop @backlog-mobile
  Scenario Outline: Following a citation to a reply older than what is loaded
    Given the user's message cites a sentence from a reply older than the loaded history
    And <history>
    When the user follows the citation
    Then <result>

    Examples:
      | history                                        | result                                                              |
      | the reply is a few pages back                  | older history loads until the reply is shown, highlighted           |
      | the thread has no older history                | the cited response is shown as unavailable                          |
      | loading older history fails                    | "Could not load the cited response" is shown                        |
      | the reply is further back than 20 pages        | loading stops and the cited response is shown as unavailable        |
      | the user follows another link while it loads   | loading stops and the citation does not take the user back          |

  # Upstream #37813: following a citation scrolled to the reply but left the focus behind, so a screen reader stayed where it was.
  @desktop @backlog @priority-low
  Scenario: Following a citation moves the keyboard focus to the cited reply
    Given the draft replies to an earlier response that is out of sight
    When the user follows the link to that response from the keyboard
    Then the response is shown and has the keyboard focus, so a screen reader reads on from it
    But a user who has started typing meanwhile keeps the focus where they type

  # Upstream #29711: history loaded for an old search result put a newer answer above the question
  # and the older answer when long reasoning lay between them.
  @shared @backlog @priority-high
  Scenario Outline: Opening <target> from long ago keeps the conversation in order
    Given an old turn holds a question, an answer, more than 1 MB of reasoning and a second answer
    And that turn is older than the loaded history
    When the user opens <target> in that turn
    Then the question, the first answer and the second answer show in that order
    And the newer turns follow them

    Examples:
      | target          |
      | a search result |
      | a citation      |

  # Upstream #15703: a quote in a sent message opens to what it quoted and what the user said.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A quote in a sent message shows the quoted text and the user's comment
    Given the user sent a message quoting a reply with the comment "Too slow?"
    When the user opens the quote in the sent message
    Then the quoted text and "Too slow?" are shown
    And the user can go to the quoted reply from there

  # Upstream #17017: a thread link holds the thread's id; its label is the thread's title now.
  # Upstream #26485: on the phone every thread link read "Thread no longer available".
  @shared @backlog-desktop @backlog-mobile
  Scenario Outline: A thread link in a message shows the thread's title now
    Given a reply links to thread "t2" with the label "Old name"
    And <thread>
    When the user looks at the reply
    Then the link reads <label>

    Examples:
      | thread                                                  | label                                  |
      | "t2" is titled "Fix checkout" in the reply's environment | "Fix checkout" and opens "t2"         |
      | "t2" is not known in the reply's environment             | "Old name"                             |

  @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: Copying a thread link gives back a link by the thread's id
    Given a reply links to thread "t2"
    When the user copies the reply
    Then the copied text links "t2" by its id, not by a baked title

  @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: A thread link with an escaped id still finds the thread
    Given a reply links to thread "t2" with its id percent-encoded
    When the user follows the link
    Then thread "t2" opens

  # Upstream #21505: thread links open threads on other connected environments.
  @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: A thread link opens a thread on another connected environment
    Given the client is connected to "laptop" and "server"
    And a reply on "laptop" links to thread "t9", which lives on "server"
    When the user follows the link
    Then thread "t9" on "server" opens

  # Upstream #26239: the thread links an agent is given name the environment that holds the
  # thread and carry no title; an agent mentions a thread only by that link.
  @backlog @mc
  Scenario: A thread link an agent is given names the thread's environment and no title
    Given the agent in "Fix login" on "laptop" delegated a task that runs on "server"
    When the agent reads the task's result
    Then its link names "server" and the task's thread, and no title

  # Upstream #26239: a link names its environment, so it opens exactly that thread, and one the
  # client cannot reach says so instead of going nowhere. Links of the old form still resolve.
  # Upstream #34657: a link to a thread on an environment the client does not know renders as
  # "Thread on another machine" instead of opening a blank pane.
  @backlog-desktop @backlog-mobile @shared
  Scenario Outline: A thread link that names its environment opens only that thread
    Given a reply links to thread "t9" on "<environment>"
    And <state>
    When the user looks at the reply
    Then the link <result>

    Examples:
      | environment | state                                         | result                                                 |
      | server      | the client is connected to "server"           | reads the current title of "t9" and opens it on "server" |
      | server      | the client is not connected to "server"       | reads "Thread on another machine" and opens nothing     |
      | laptop      | "t9" was deleted from the reply's environment | reads "Thread no longer available" and opens nothing    |

  # Upstream #26239
  @backlog-desktop @backlog-mobile @shared @priority-low
  Scenario: A thread link of the old form without an environment still resolves
    Given a reply on "laptop" links to thread "t2" without naming an environment
    And "t2" lives on "laptop"
    When the user follows the link
    Then thread "t2" on "laptop" opens

  # Upstream #32830: a thread the client had not loaded read "Thread no longer available" until searched for.
  @mc @shared @mobile @backlog-desktop @backlog-mobile @backlog-mc
  Scenario: A thread link to a thread the client has not loaded shows its title and project
    Given a reply links to thread "t2", titled "Fix checkout" in the project "shop"
    And the client has not loaded "t2"
    When the user looks at the reply
    Then the link reads "Fix checkout" with the icon of "shop"
    And it opens "t2" even while its title is still being read or the client is offline
    And an archived "t2" is shown the same way, but a deleted one reads "Thread no longer available"

  # Upstream #30709: a thread link written with its address in angle brackets was read as a nested link.
  @backlog-desktop @backlog-mobile @shared @mobile @priority-low
  Scenario: A thread link with its address in angle brackets is one link
    Given a reply links to thread "t2" as "[Essay](<hal-c2://thread/laptop/t2>)"
    When the user looks at the reply
    Then one link to "t2" is shown, reading its title

  @desktop @backlog @priority-low
  Scenario: A selection too long to cite says so
    Given the user selected more than 8,000 characters of the agent's reply
    Then the cite action reads "Shorten selection" and cannot be used

  # Legacy: apps/web/src/lib/selectionActions.ts, assistantTextSelection.ts (captureAssistantTextSelection)
  @backlog @desktop
  Scenario: The cite action waits until the mouse is released
    Given the user is dragging to select a sentence of the agent's reply
    Then the cite action is not shown while the button is held
    When the user releases the mouse button
    Then the cite action appears beside where the button was released

  @backlog @desktop
  Scenario: A double click is given time to become a triple click before the cite action appears
    When the user double-clicks a word of the agent's reply
    Then the cite action appears only after half a second without a third click
    When the user clicks a third time within that half second
    Then the cite action appears once, for the paragraph the third click selected

  @backlog @desktop
  Scenario Outline: A selection that cannot belong to one reply is not offered for citation
    Given the user selected text that <reaches>
    Then no cite action is offered

    Examples:
      | reaches                                          |
      | runs from one agent reply into another           |
      | includes a button, field or other control's text |

  # Upstream #17713: a triple click ran on through the tool row and the next reply's hidden
  # heading, none of which can be selected, so the reply ending before a tool call lost Cite.
  @backlog @desktop @priority-low
  Scenario: The last paragraph of a reply followed by a tool call can be cited
    Given the agent wrote "Recording your answers in the session note:" and then ran a command
    When the user triple-clicks that line
    Then the cite action is offered
    And citing it quotes exactly "Recording your answers in the session note:"

  @backlog @desktop
  Scenario: Buttons and hidden text inside a reply are left out of the quote
    Given the agent's reply has a copy button and hidden text between two paragraphs
    When the user selects from the first paragraph to the second and cites it
    Then the quote holds both paragraphs without the button's label or the hidden text

  @backlog @desktop
  Scenario Outline: The cite action goes away when the user does something else
    Given the cite action is shown for a selected sentence
    When the user <does>
    Then the cite action goes away

    Examples:
      | does                       |
      | right-clicks               |
      | resizes the window         |
      | switches to another window |
      | presses Escape             |

  # Upstream #15818: Cite never came back after a scroll; it now goes away while the thread
  # scrolls and returns beside the selection once scrolling stops, unless the selection is out of
  # view or the user pressed Escape.
  @backlog @desktop
  Scenario Outline: The cite action comes back once scrolling stops
    Given the cite action is shown for a selected sentence
    And <beforehand>
    When the user scrolls the thread
    Then the cite action goes away
    When the scrolling stops with the sentence <view>
    Then the cite action <result>

    Examples:
      | beforehand                     | view        | result                      |
      | the user has done nothing else | in view     | returns beside the sentence |
      | the user has done nothing else | out of view | stays away                  |
      | the user pressed Escape        | in view     | stays away                  |

  # Legacy: apps/web/src/lib/assistantTextSelection.ts (findAssistantCitationText)
  @backlog @desktop
  Scenario: A sentence that appears twice in a reply is found by the words around it
    Given the user cited a sentence that appears twice in the same reply
    And the words just before or after the cited one differ from the other
    When the user follows the citation
    Then the occurrence the user cited is highlighted

  @backlog @desktop
  Scenario: A cited sentence that cannot be told apart from another is not guessed
    Given the user cited a sentence that appears twice in the same reply with the same words around it
    When the user follows the citation
    Then the reply is shown without a highlight
    And the user is told "The quoted text has changed"

  @backlog @desktop
  Scenario: A citation is still found after the reply's text is reflowed
    Given the user cited lines of code from a reply
    And the reply's indentation, tabs or line endings have changed since
    When the user follows the citation
    Then the cited lines are highlighted

  @backlog @desktop
  Scenario: A citation the composer cannot take is refused
    Given the composer cannot take text because the agent is waiting on an answer
    When the user selects a sentence in the agent's reply and cites it
    Then the user is told "The composer is not ready" and to try again once that is resolved
    And the draft is unchanged

  @desktop @backlog
  Scenario: The cite action can be reached and dismissed from the keyboard
    Given the user selected a sentence of the agent's reply
    When the user presses Tab
    Then focus moves to the cite action
    When the user presses Escape
    Then the cite action goes away and the selection stays

  @desktop @backlog @priority-low
  Scenario: A citation in the draft shows a short form of what it quotes
    Given the draft cites a paragraph of 200 characters with no comment
    Then the citation shows its first 64 characters followed by an ellipsis
    And pointing at the citation offers "View source"
    When the user adds the comment "Too slow?"
    Then the citation shows "Too slow?" instead

  @desktop @backlog
  Scenario Outline: A citation's comment is written with the keyboard
    Given the user is writing the comment of a citation
    When the user presses <keys>
    Then <result>

    Examples:
      | keys                       | result                                   |
      | Enter                      | the comment is saved                     |
      | Command or Control + Enter | the comment is saved and the message is sent |
      | Shift + Enter              | a new line is added to the comment       |
      | Escape                     | the comment is not changed               |

  @desktop @backlog
  Scenario: A comment over the limit cannot be saved
    Given the user is writing the comment of a citation
    When the comment is longer than 8,000 characters
    Then the user is told "Comments can contain up to 8,000 characters."
    And saving reads "Shorten comment" and cannot be used

  @desktop @backlog
  Scenario: A comment being written is kept when the user clicks away
    Given the user is writing the comment "Too slow?" of a citation
    When the user clicks elsewhere in the composer
    Then the citation carries the comment "Too slow?"

  @desktop @backlog
  Scenario: Following a citation to a reply that is not loaded yet loads earlier turns
    Given the thread has more turns than are loaded
    And the user's message cites a reply from the oldest turns
    When the user follows the citation
    Then earlier turns are loaded until the cited reply is found
    And the cited reply is shown with the sentence highlighted

  # Upstream #18423: opening a citation unfolds the imported reply it quotes.
  @desktop @backlog
  Scenario: Following a citation to a folded reply of an imported thread unfolds it
    Given the thread was imported from another agent and its earlier replies are folded
    And the user's message cites a sentence from one of those replies
    When the user follows the citation
    Then the cited reply is unfolded
    And it is shown with the sentence highlighted

  @desktop @backlog
  Scenario: Following a citation gives up after 20 pages of earlier turns
    Given the thread has far more turns than 20 pages hold
    And the user's message cites a reply older than all of them
    When the user follows the citation
    Then the user is told "Could not load the cited response"
    And is told to load earlier turns and click the citation to try again
    And the saved quote is unchanged

  @desktop @backlog
  Scenario Outline: A citation that cannot be followed explains why
    Given the user's message cites <source>
    When the user follows the citation
    Then the user is told "<title>"
    And the selected text is still saved in the citation

    Examples:
      | source                                      | title                                                |
      | a reply that has been removed from the thread | The cited response is unavailable                  |
      | a message the user wrote                    | The citation does not refer to an assistant response |

  @desktop @backlog
  Scenario: Following a citation to a reply inside a folded turn opens the turn
    Given the cited reply is inside a folded turn
    When the user follows the citation
    Then the turn's work is opened
    And the cited reply is shown with the sentence highlighted

  @desktop @backlog
  Scenario Outline: Moving the view cancels a citation that is still being positioned
    Given the user followed a citation and the view is still moving to it
    When the user <moves>
    Then the view stops going to the cited reply
    And the user's own position is kept

    Examples:
      | moves                              |
      | turns the mouse wheel              |
      | drags on a touch screen            |
      | clicks in the thread               |
      | presses an arrow, Page, Home or End key |
      | presses Escape                     |

  @desktop @backlog
  Scenario: The cited sentence is highlighted briefly and then left alone
    When the user follows a citation to an earlier reply
    Then the cited sentence pulses once and stays highlighted for a moment
    And the highlight fades without repainting continuously

  @desktop @backlog @priority-low
  Scenario: With reduced motion the cited sentence is highlighted without pulsing
    Given the operating system asks for reduced motion
    When the user follows a citation to an earlier reply
    Then the cited sentence is highlighted without a pulse

  @mc
  Scenario: A client following a thread receives its live updates
    Given a client is following the thread
    When the agent writes more of its reply
    Then the client receives the new text without asking again
    And a burst of streamed text arrives as one update

  @mc
  Scenario: A client that falls behind catches up from where it was
    Given a client is following a thread whose agent streams faster than the client reads
    When the client falls too far behind
    Then the client is told to resync
    And it receives everything since its last position without gaps

  @shared @backlog-desktop @backlog-mobile
  Scenario: Sending on an older thread does not jump to the top
    Given a thread from before runs existed
    When the user sends a message
    Then the view stays at the bottom

  @shared @backlog-desktop @backlog-mobile
  Scenario Outline: Opening or closing a fold at the bottom keeps the view at the bottom
    Given the user is at the bottom of a thread
    When the user <toggles> the last <fold>
    Then the view is still at the very bottom, including tool output that renders late

    Examples:
      | toggles | fold          |
      | opens   | tool group    |
      | opens   | thinking fold |
      | closes  | tool row      |

  @shared @backlog-desktop @backlog-mobile
  Scenario: Opening a fold while scrolled up keeps the row in place
    Given the user has scrolled up in a thread
    When the user opens a tool group
    Then the tool group stays where it was on screen

  # Upstream #33262: right-clicking an email address in a message offered no way to copy it.
  @backlog @desktop @priority-low
  Scenario: An email link's menu copies the address
    Given a message links "mailto:alice@example.com?subject=Hi"
    When the user opens the link's menu and chooses Copy Email Address
    Then "alice@example.com" is copied

  # Upstream #33038: at the bottom of a thread, "Next turn" was offered and did nothing.
  @desktop @backlog @priority-low
  Scenario: Moving to the next turn is not offered at the bottom of the thread
    Given the thread has ten turns and the last five are on screen
    When the user scrolls to the bottom
    Then moving to the next turn is not offered

  # Upstream #34003: opening an accordion in a tall HTML preview made the timeline jump.
  @backlog @shared @priority-low
  Scenario: An HTML preview growing in the timeline stays where it is
    Given a tall HTML preview is on screen near the bottom of the thread
    When the user opens an accordion inside it
    Then the preview stays where it was on screen
  # Upstream #30768: a provider's scratch file named as a plain path could not be followed, and a
  # shortened one such as "/tmp/claude-1000/..." became a broken file chip.
  @backlog @shared @priority-low
  Scenario: A scratch file the agent names by its plain path can be followed
    Given the agent's reply names its scratch file "/tmp/claude-1000/notes/plan.md" as a plain path
    When the user follows it
    Then the scratch file opens
    And a shortened path that names no file stays plain text
  # Upstream #24417: clicking Load earlier turns on an older agent-started run that spanned several activity-only pages loaded only one page.
  @backlog-desktop @backlog-mobile @shared
  Scenario: Loading earlier turns continues past activity-only pages of an agent-started run in one click
    Given an older completed agent-started run spans several activity-only history pages before its turn start
    When the user clicks "Load earlier turns" once
    Then HAL-C2 continues loading through the activity-only pages until the turn start appears
  # Upstream #34899: clicking empty margin beside messages stopped auto-follow during streaming;
  # only clicking or dragging the scrollbar lane should pause auto-follow.
  @backlog @desktop @priority-low
  Scenario: Clicking empty padding beside streaming messages keeps following the stream
    Given a reply is streaming and the timeline is following the bottom
    When the user clicks empty padding beside the messages
    Then the timeline keeps following the streaming reply
    When the user clicks or drags the scrollbar lane
    Then auto-follow pauses

  # Upstream #35074: dragging a text selection across messages broke when the virtualized list
  # recycled off-screen rows during scrolling.
  @backlog @desktop @priority-low
  Scenario: Dragging a text selection across messages stays continuous while scrolling
    Given a thread has enough messages that rows are virtualized off-screen
    When the user drags a text selection across messages while scrolling the timeline
    Then the selection stays continuous from the starting message through the scrolled destination without resetting
  # Upstream #35405: on a long agent-started thread whose initial snapshot did not fold work,
  # clicking "Load earlier turns" looked up the cursor in the folded page, missed it, and dropped
  # the entire middle of the thread.
  @backlog-desktop @backlog-mobile @mc @shared
  Scenario: Loading earlier turns on a long agent-started thread does not drop the middle
    Given a long thread was started by an agent with no user turn and has earlier messages and work rows
    When the user clicks "Load earlier turns" from the initial snapshot
    Then the MC resolves the cursor against the unfolded rows and returns the adjacent earlier page without dropping middle messages

  # Upstream #32334: triple-click selects the whole line around links and file chips.
  @backlog @desktop @priority-low
  Scenario: Selecting a line includes its links
    When the user triple-clicks text on a line containing a web link and a file reference
    Then the selection spans the whole line including both references

  # Upstream #33036: minimap Next turn no longer sticks on adjacent user messages.
  @backlog @desktop
  Scenario: Next turn advances past consecutive messages
    Given two user messages in a row precede a later turn
    When the user chooses Next turn twice from the first message
    Then the conversation advances to the second message and then the later turn

  # Upstream #27209: arrow and page keys scroll the conversation again after a click or F6.
  @backlog @desktop @priority-high
  Scenario: Keyboard scrolling follows conversation focus
    Given the user focuses the conversation by clicking empty space or using F6
    When the user presses an arrow or page key
    Then the conversation scrolls in the requested direction

  # Upstream #24045: horizontal table scrolling preserves timeline follow.
  @shared @priority-high
  Scenario: Scrolling across a wide table keeps following the reply
    Given the timeline is following a streaming reply
    When the user scrolls horizontally across a table with a slight upward drift
    Then the timeline keeps following new text

  # Upstream #36364: relative citations resolve in the checkout the agent entered.
  @backlog-desktop @backlog-mobile @mc @shared @priority-high
  Scenario: Relative citations resolve in the checkout the agent entered
    Given the agent changed into another checkout and cited a relative file found only there
    When the user follows the citation
    Then the file opens from that checkout even if it is not registered as a project

  # Upstream #28469: Windows paths outside the project stay absolute.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Windows paths outside the project stay absolute
    Given the agent cites a Windows file outside the workspace
    When the user copies its path from the timeline
    Then the displayed and copied paths retain the drive letter without a project prefix

  # Upstream #36858: Cite is offered for text an agent sent with send_to_user.
  @backlog-desktop @backlog-mobile @shared @priority-high
  Scenario: The user can cite text sent mid-turn by an agent
    Given the agent used "send_to_user" to send a progress report
    When the user cites a sentence from that report in a message
    Then following the citation reveals the sentence in the original report
