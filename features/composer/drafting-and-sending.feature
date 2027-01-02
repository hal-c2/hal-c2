# Sources:
#   https://github.com/pingdotgg/t3code/pull/38917
#   https://github.com/pingdotgg/t3code/pull/31880
#   https://github.com/pingdotgg/t3code/pull/30947
#   https://github.com/pingdotgg/t3code/pull/36732
#   https://github.com/pingdotgg/t3code/pull/22777
#   docs/user/composer.md (message limits, sending, background prompts, multiple models)
#   packages/qml/HalC2/Bricks/Composer.qml (text sync, submit, draft target, the folding toolbar, Send's accent)
#   apps/desktop-qt/tests/tst_Composer.qml
#   apps/desktop-qt/src/native/ComposerController.cpp (isSendBusy while a message is on its way)
#   packages/qml/HalC2/Bricks/Timeline.qml (Sending…)
#   apps/desktop-qt/tests/tst_ComposerKeyboard.qml
#   apps/tui/src/components/ChatView.tsx (reply draft, send status, new thread composer)
#   apps/web/src/composer-logic.ts (submission intents, send shortcut)
#   apps/web/src/composerDraftStore.ts (per-thread drafts)
#   apps/web/src/components/chat/composerSubmission.ts (length validation)
#   apps/web/src/components/ChatView.tsx (send path, offline, background send, multi-model)
#   packages/contracts/src/settings.ts (sendShortcut)
#   apps/web/src/components/composerFooterLayout.ts, apps/web/src/components/chat/ChatComposer.tsx (when the composer shrinks to one line)
#   apps/web/src/components/chat/CompactComposerControlsMenu.tsx (controls of a narrow composer)
#   https://github.com/pingdotgg/t3code/pull/15050
#   https://github.com/pingdotgg/t3code/pull/25869
#   https://github.com/pingdotgg/t3code/pull/27522
#   https://github.com/pingdotgg/t3code/pull/34810
#   https://github.com/pingdotgg/t3code/pull/27079

Feature: Drafting and sending a message
  The user writes a turn and sends it to the agent. Drafts survive switching
  away, sending never loses text, and a message that cannot be sent says why.

  Background:
    Given a project with an open thread
    And the thread's provider is ready

  @desktop @tui
  Scenario: Enter sends the message
    Given the user has typed "Fix the failing test"
    When the user presses Enter
    Then the message "Fix the failing test" is sent to the agent
    And the composer is empty

  @desktop
  Scenario: Shift+Enter starts a new line instead of sending
    Given the user has typed "first line"
    When the user presses Shift+Enter and types "second line"
    Then the draft holds two lines
    And nothing has been sent

  @desktop
  Scenario Outline: The send shortcut setting decides what Enter does
    Given the send shortcut setting is "<setting>"
    And the user has typed <draft>
    When the user presses <keys>
    Then <outcome>

    Examples:
      | setting                          | draft               | keys      | outcome                          |
      | Enter                            | "hello"             | Enter     | the message is sent              |
      | Mod+Enter for multiline prompts  | "hello"             | Enter     | the message is sent              |
      | Mod+Enter for multiline prompts  | two lines           | Enter     | a new line is added to the draft |
      | Mod+Enter for multiline prompts  | two lines           | Mod+Enter | the message is sent              |
      | Mod+Enter                        | "hello"             | Enter     | a new line is added to the draft |
      | Mod+Enter                        | "hello"             | Mod+Enter | the message is sent              |

  @backlog @mobile @priority-low
  Scenario: A hardware keyboard on the phone follows the send shortcut setting
    Given the send shortcut setting is "Mod+Enter"
    And the user has typed "hello" on a hardware keyboard
    When the user presses Enter
    Then a new line is added to the draft

  @desktop
  Scenario: mod+alt+Enter starts a new thread in the background
    Given the user is writing the first message of a new thread
    When the user presses mod+alt+Enter
    Then a new thread starts with that message in the background
    And no window shortcut takes the key instead

  # As the web, a sent message leaves the composer at once and comes back if the
  # send fails (A send the MC rejects restores the draft).
  @desktop @dropped
  Scenario: The draft stays until the send is confirmed
    Given the user has typed "keep me"
    When the user sends the message
    Then the draft still reads "keep me" until the thread confirms the send
    And the draft clears once the send is confirmed

  @desktop
  Scenario: Switching threads before the draft syncs does not leak text into the new thread
    Given the user has just typed "for thread A" in thread A
    When the user switches to thread B before the draft is saved
    Then thread B's draft does not contain "for thread A"

  # Upstream #22777: arrow keys in an Arabic line stopped at inline code, since the editor took
  # its direction from the whole composer rather than the line.
  @desktop @backlog
  Scenario: The arrow keys in a right-to-left line move the way the line reads
    Given the user typed "اكتب دالة `sumBy` تجمع القيم" in the composer
    When the user walks the line with the left arrow
    Then the caret moves on through the code to the end of the line
    And a new line started with Shift+Enter keeps reading right to left

  @desktop @tui @mobile @priority-high
  Scenario: Each thread keeps its own draft
    Given the user has typed "draft for A" in thread A
    When the user switches to thread B and back to thread A
    Then thread A's draft reads "draft for A"
    And thread B's draft is empty

  @desktop @mobile @tui @priority-high
  Scenario: The thread says a message is sending until its MC takes it
    Given the user has typed "Fix the failing test"
    When the user sends it before the MC answers
    Then the thread says the message is sending
    When the MC takes the message
    Then the thread no longer says the message is sending

  @desktop
  Scenario: A new thread's first message leaves the composer as it is sent
    Given the user starts a new thread in the project
    And the user has typed "Fix the failing test"
    When the user sends it before the MC answers
    Then the composer is empty
    And the thread says the message is sending
    When the MC takes the message
    Then the thread no longer says the message is sending

  # Upstream #27522: a new thread asked for itself before it existed, was taken for deleted and
  # never showed its first run until the app reloaded.
  @backlog-desktop @backlog-mobile @desktop @mobile @tui @priority-high
  Scenario: A new thread's first reply shows without reloading
    Given the user starts a new thread in the project
    When the user sends "Reply with one word" and the agent replies
    Then the thread shows the agent's reply as it streams
    And the reply is still shown after the user switches to another thread and back

  @desktop
  Scenario: Text typed while a new thread starts carries over to the thread
    Given the user starts a new thread in the project
    And the user has typed "Fix the failing test"
    When the user sends it before the MC answers
    And the user types "and the lint" while it is sending
    And the MC takes the message
    Then the new thread's composer reads "and the lint"

  @desktop
  Scenario: A new thread's prompt that failed to start survives a restart
    Given the user starts a new thread in the project
    And the user has typed "Fix the failing test"
    And the user attaches the image "screen.png"
    When the user sends it and the MC cannot start the thread
    And the user restarts the app
    Then the new thread's draft reads "Fix the failing test" with "screen.png"

  @tui
  Scenario: Text typed while a message is sending is kept
    Given the user has sent "first"
    And the reply is still sending
    When the user types "second"
    Then the draft reads "second" after the send completes

  # The limit was the upstream server's, on what one turn could carry. The MC sends a
  # message that long as a file instead (mc/orchestration/composer-context.feature),
  # so the composer no longer refuses it.
  @desktop @mobile @dropped @priority-high
  Scenario: A message over the character limit is refused before sending
    Given the user has typed a prompt 10 characters over the 120,000-character limit
    When the user tries to send it
    Then the message is not sent
    And the user is told the prompt is 10 characters over the limit and to shorten or split it

  @desktop @mobile @priority-high
  Scenario: A message over 120,000 characters is sent whole
    Given the user has typed a prompt 10 characters over the 120,000-character limit
    When the user tries to send it
    Then the whole prompt is sent to the MC

  @desktop @tui @mobile @priority-high
  Scenario: Sending while disconnected keeps the draft
    Given the environment is disconnected
    And the user has typed "are you there"
    When the user tries to send it
    Then the user is told the message was not sent because they are not connected
    And the draft still reads "are you there"

  @desktop @tui @mobile @priority-high
  Scenario: A send the MC rejects restores the draft
    Given the user has typed "do the thing"
    When the user sends it and the MC rejects the message
    Then the user sees why the send failed
    And the draft reads "do the thing" again

  @desktop @tui
  Scenario: The first message of a new thread creates the thread and starts its turn
    Given the user is starting a new thread in the project
    When the user sends "Set up the linter"
    Then a thread titled from "Set up the linter" is created
    And its first turn starts with that message

  @desktop
  Scenario: A background prompt starts a thread without leaving the composer
    Given the user is writing the first message of a new thread
    When the user sends it in the background
    Then a new thread starts with that message
    And the user is told it started in the background with a way to open it
    And the composer is ready for another prompt

  @desktop
  Scenario: A background prompt that fails can be restored
    Given the user sent "refactor utils" in the background
    When the background thread fails to start
    Then the user is told the background prompt could not be sent
    And the user can restore "refactor utils" into the composer

  @backlog @desktop
  Scenario: A failed background prompt is not restored over a newer draft
    Given the background prompt "refactor utils" could not be sent
    And the user has since typed "add tests" in that composer
    When the user asks to restore the failed prompt
    Then the composer still reads "add tests"
    And the user is told to send or clear the current prompt before restoring

  @backlog @desktop
  Scenario: A background start that cannot open a fresh composer still starts the thread
    Given the user is writing the first message of a new thread
    And a fresh draft cannot be opened
    When the user sends it in the background
    Then the thread starts with that message
    And the user is told "Could not open a fresh composer"

  @backlog @desktop
  Scenario: A background start that fails after the user moved on points back to its draft
    Given the user sent a first message in the background and a fresh draft opened
    When the thread fails to start
    Then the user is told "Background task failed" with the reason
    And the notice offers to open the draft that failed

  @desktop
  Scenario: One prompt starts a thread for each chosen model
    Given the project is a Git repository
    And the user is starting a new thread
    When the user chooses two models and a base branch and sends "Add caching"
    Then one thread per model starts with "Add caching"
    And each thread works in its own worktree

  # Upstream #25869: the desktop composer no longer collapses while scrolling, and its
  # "Collapse composer on scroll" setting is gone. Dropped to follow upstream.
  @dropped @desktop
  Scenario: Scrolling a long conversation shrinks the composer to one line
    Given the conversation is longer than the window and "Collapse composer on scroll" is on
    And the draft holds one line of text
    When the user scrolls the conversation
    Then the composer shrinks to one line showing the draft
    When the user clicks into the composer
    Then the composer is back at its full size

  # Upstream #25869: dropped with the collapsing composer.
  @dropped @desktop
  Scenario Outline: The composer keeps its size while it has something to show
    Given the conversation is longer than the window and "Collapse composer on scroll" is on
    And <state>
    When the user scrolls the conversation
    Then the composer keeps its full size

    Examples:
      | state                                              |
      | the draft holds several lines of text              |
      | a suggestion list is open                          |
      | the stash is open                                  |
      | the agent's task list is open                      |
      | the user is dragging a file over the composer      |
      | the thread's worktree is still being prepared      |
      | no provider can be used                            |
      | the environment cannot be reached                  |
      | the last send was refused and the reason is shown  |
      | a draft image may not have been saved              |

  # Upstream #25869: dropped with the collapsing composer.
  @dropped @desktop @priority-low
  Scenario: A conversation that fits the window never shrinks the composer
    Given the conversation is shorter than the window
    When the user scrolls the conversation
    Then the composer keeps its full size

  # Upstream #25869: dropped with the collapsing composer.
  @dropped @desktop @priority-low
  Scenario: Clicking away or switching windows does not shrink or grow the composer
    Given the composer is at its full size
    When the user clicks a message in the conversation
    Then the composer keeps its full size
    Given the composer has shrunk to one line
    When the user switches to another application and back
    Then the composer is still one line

  # Upstream #25869: dropped with the collapsing composer.
  @dropped @desktop @priority-low
  Scenario: A shrunk composer still shows the draft's images
    Given the draft carries five images and the composer has shrunk to one line
    Then three of the images are shown small beside the draft
    And the composer says two more images are attached
    When the user chooses to see the rest
    Then the composer is back at its full size showing all five

  # Upstream #25869: dropped with the collapsing composer.
  @dropped @desktop @priority-low
  Scenario: A control opened by its shortcut grows the composer first
    Given the composer has shrunk to one line and its controls are hidden
    When the user presses the model picker shortcut
    Then the composer is back at its full size with the model picker open

  # Upstream #28057: the reasoning effort moved into the model control, so plan is what folds.
  @desktop
  Scenario: A narrow composer folds its controls into one menu instead of wrapping
    Given the composer offers its plan and access controls
    When the composer is too narrow to show all its controls
    Then its toolbar is still one line
    And plan is offered in its menu of further controls
    And the model can still be chosen beside it
    When the user chooses "Plan" in that menu
    Then plan mode is requested

  @desktop
  Scenario: Send stands out only when there is something to send
    Given the composer is empty
    Then the send control cannot be used
    When the user types "hello" into the composer
    Then the send control can be used and is the composer's accent

  # Upstream #15050: mod+alt+enter on an existing thread sends and opens a new thread
  @shared @backlog-desktop @backlog-mobile
  Scenario: Send and start a new thread from an existing thread
    Given the user has written a follow-up in an existing thread
    When the user uses Send and Start New Thread
    Then the message is sent as usual, queued or steered while a turn runs
    And a fresh composer opens for new work

  # Upstream #34810: when the send shortcut requires Mod+Enter, Mod+Enter on a new thread sent in
  # the background instead of the foreground.
  @backlog @desktop @priority-high
  Scenario: Mod+Enter sends a new thread in the foreground when Enter inserts a newline
    Given the send shortcut setting is "Mod+Enter"
    And the user has drafted a new thread
    When the user presses Mod+Enter
    Then the new thread starts in the foreground
    And pressing Mod+Shift+Enter instead starts a new thread in the background

  # Upstream #31880: reopened composer drafts keep quote spacing and show the caret.
  @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: A reopened draft keeps quote spacing
    Given a comment follows a quote without a blank line
    When the user leaves the thread and returns
    Then the comment still immediately follows the quote

  # Upstream #31880: reopened composer drafts keep quote spacing and show the caret.
  @backlog @desktop @mobile @priority-high
  Scenario: Reopening a long draft keeps the insertion point in view
    Given the insertion point is at the end of a long draft
    When the draft reopens while the terminal has focus
    Then the end of the draft is visible

  # Upstream #27079: pressing Enter in an empty composer when the primary button was Resume thread did nothing.
  @backlog @desktop
  Scenario: Pressing Enter in an empty prompt resumes an interrupted thread
    Given a thread's latest run was interrupted so the composer's primary action is "Resume thread"
    And the prompt is empty
    When the user presses Enter in the composer
    Then the interrupted thread resumes

  # Upstream #38917: an older server took Resume for an empty message, and the turn could not start.
  @backlog @shared @priority-low
  Scenario: Resuming a stopped thread on an MC from before Resume asks the agent to continue
    Given a stopped thread is on an older MC that does not know Resume
    When the user resumes the thread without writing anything
    Then the agent is asked to continue where it left off
    And no empty message appears in the thread

  # Upstream #30947: a send waiting on attachment uploads cleared the active composer when it
  # finished even if the user had already switched to another thread.
  @backlog @desktop @priority-high
  Scenario: A send that finishes after leaving its thread does not clear the open thread's composer
    Given the user sends a message with an attachment in thread "t1" whose upload takes a moment
    And while the upload is still in flight the user switches to thread "t2" and types a draft
    When the send in "t1" finishes
    Then the draft in thread "t2" remains intact in the composer

  # Upstream #36732: discarding a draft while a pasted image was still compressing let the late
  # compression result recreate an image-only draft and broke Undo on a discarded new-thread draft.
  @backlog @desktop
  Scenario: Discarding a draft cancels in-flight image compression so it stays discarded
    Given the user pasted an image into a thread draft and compression is still running
    When the user discards the draft before compression finishes
    And the image compression finishes afterward
    Then the draft stays discarded and does not reappear as an image-only draft
    And choosing Undo restores the saved prompt text without the cancelled image
