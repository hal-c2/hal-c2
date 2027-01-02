# Sources:
#   https://github.com/pingdotgg/t3code/pull/39569
#   https://github.com/pingdotgg/t3code/pull/38005
#   https://github.com/pingdotgg/t3code/pull/37398
#   https://github.com/pingdotgg/t3code/pull/38476
#   https://github.com/pingdotgg/t3code/pull/35897
#   https://github.com/pingdotgg/t3code/pull/35574
#   https://github.com/pingdotgg/t3code/pull/36357
#   https://github.com/pingdotgg/t3code/pull/28388
#   https://github.com/pingdotgg/t3code/pull/23617
#   https://github.com/pingdotgg/t3code/pull/23626
#   https://github.com/pingdotgg/t3code/pull/24331
#   https://github.com/pingdotgg/t3code/pull/19483
#   https://github.com/pingdotgg/t3code/pull/22072
#   https://github.com/pingdotgg/t3code/pull/20391
#   https://github.com/pingdotgg/t3code/pull/17364
#   https://github.com/pingdotgg/t3code/pull/15537
#   https://github.com/pingdotgg/t3code/pull/18789
#   https://github.com/pingdotgg/t3code/pull/11337
#   https://github.com/pingdotgg/t3code/pull/25457
#   https://github.com/pingdotgg/t3code/pull/22874
#   docs/user/question-attachments.md
#   apps/tui/src/userInput.ts
#   apps/tui/src/components/ChatView.tsx (question panel, defer and reopen)
#   apps/web/src/components/chat/ComposerPendingUserInputPanel.tsx
#   apps/web/src/components/ChatView.tsx (answers wait for their uploads)
#   apps/web/src/components/chat/ComposerPrimaryActions.tsx (question navigation, plan follow-up)
#   apps/web/src/pendingUserInput.ts, apps/web/src/questionAttachments.ts (what counts as an answer, files across a request's questions)
#   packages/qml/HalC2/Bricks/Composer.qml (Implement, approvals waiting)
#   apps/mobile/src/features/threads/PendingUserInputCard.tsx (fold away, not resumable, submit lock)
#   apps/mobile/src/features/threads/QuestionAttachments.tsx (capability, too many, resolved elsewhere)
#   apps/mobile/src/features/threads/QuestionAnswerHistory.tsx (answered question with files)
#   apps/mobile/src/lib/threadActivity.ts (typed answer or picked option, answers built per question)
#   https://github.com/pingdotgg/t3code/pull/34806
#   https://github.com/pingdotgg/t3code/pull/34855
#   https://github.com/pingdotgg/t3code/pull/33353
#   https://github.com/hal-c2/hal-c2/issues/3511 (files and review comments held with an answer)

Feature: Answering the agent's questions from the composer
  When the agent asks the user questions, the composer becomes the place to
  answer them. Answers can be picked, typed or put off, and the plan the agent
  proposed can be implemented from here.

  Background:
    Given the agent has asked "Which database?" with options "Postgres" and "SQLite"

  @tui
  Scenario: Picking an option answers the question
    When the user picks "Postgres" and submits
    Then the agent receives "Postgres" as the answer
    And the user is told the answer was sent

  @tui
  Scenario: A typed answer wins over a picked option
    Given the user picked "SQLite"
    When the user types "MySQL" and submits
    Then the agent receives "MySQL" as the answer

  @tui
  Scenario: A question that allows several answers takes them all
    Given the question allows several answers
    When the user picks "Postgres" and "SQLite" and submits
    Then the agent receives both answers

  @tui
  Scenario: Submitting with no answer is refused
    When the user submits without picking or typing anything
    Then the user is asked to pick an option or type an answer first
    And nothing is sent

  @tui
  Scenario: A deferred question can be reopened
    When the user puts the question off
    Then the user can write a normal message
    When the user reopens the pending question
    Then "Which database?" is shown again with its options

  # Questions of one request are stepped through one at a time, as the web did.
  @desktop
  Scenario: Questions asked while the composer is open are shown above its editor
    Given the composer is on screen
    When the agent asks two long questions in place of the first
    Then each question, its options and the answer button sit above the composer's editor as the user steps through them

  @desktop @mobile @priority-high
  Scenario: A question can be dismissed without an answer
    When the user dismisses the question without answering
    Then the agent is told the question was dismissed

  @desktop @priority-high
  Scenario: A question that could not be dismissed stays and says why
    Given the environment refuses to dismiss the question
    When the user dismisses the question without answering
    Then the thread shows the reason, or "Failed to dismiss the question." when none is given
    And the question is still waiting for an answer

  @desktop @mobile @backlog-mobile
  Scenario: Files can be attached to a typed answer and stay with that question
    Given the user has a separate draft "unrelated"
    When the user types "use this schema" and attaches "schema.sql"
    And submits the answer
    Then the agent receives "use this schema" with "schema.sql"
    And the normal draft still reads "unrelated"

  # Upstream #15537: the strip was hidden while a question was open, so a dropped image
  # was staged and sent with no tile.
  @backlog @desktop @mobile
  Scenario: A file attached to an open question shows before the answer is sent
    Given the agent's question is waiting for an answer
    When the user drops "diagram.png" onto the thread
    Then "diagram.png" shows with the answer before it is sent

  @desktop @mobile @backlog-mobile
  Scenario: A question with only fixed choices takes no attachments
    Given the question only allows its listed options
    When the user tries to attach a file
    Then the user is told this question cannot accept attachments

  @desktop @mobile @priority-high
  Scenario: A failed answer keeps what the user wrote
    Given the user typed "MySQL"
    When submitting the answer fails
    Then the answer still reads "MySQL"

  @tui @desktop
  Scenario: A proposed plan is implemented from the composer
    Given the agent proposed a plan and the thread is idle
    When the user chooses to implement the plan
    Then a turn starts that carries out the plan

  @mobile
  Scenario: The question panel can be folded away to read the conversation
    Given the agent asked "Which database?" and "Which cache?" in one request
    And the user answered only "Which database?"
    And the user typed "Valkey" as the answer to "Which cache?"
    When the user folds the question panel away
    Then the conversation can be read and the question stays pending
    When the user opens the question panel again
    Then "Which cache?" still reads "Valkey" and "Which database?" still has "Postgres" picked

  # Upstream #20391: pending questions no longer squash the composer on narrow windows
  @backlog @desktop @mobile
  Scenario: The composer stays open while a question waits on a narrow window
    Given a narrow window
    When the agent asks a question
    Then the composer stays expanded while the question waits
    And it collapses again once the question is answered

  @mobile @priority-high
  Scenario: A question that can no longer be answered disables its controls
    Given the agent asked a question and its session can no longer take the answer
    Then the user cannot submit an answer to it

  @mobile @priority-high
  Scenario: A question already being answered cannot be submitted twice
    Given the user submitted the answer to "Which database?"
    And the answer is still on its way to the agent
    Then submitting is unavailable

  @backlog @mobile
  Scenario: An environment that does not take attachments to answers offers none
    Given the environment does not support attachments to answers
    When the user looks at a question that allows a typed answer
    Then no way of attaching a file to the answer is offered

  @backlog @mobile
  Scenario: Too many attachments on an answer are refused
    Given the answer to "Which schema?" already carries the most attachments it can
    When the user attaches another file
    Then the user is told the file could not be attached because there are too many attachments
    And the file is not attached

  @desktop
  Scenario: An answer is not sent while its files are still uploading or failed
    Given the answer to "Which database?" has a file that has not finished uploading
    When the user submits the answers
    Then the user is told "Wait for attachments to finish uploading, or remove failed uploads."
    And the question stays open with what the user wrote

  @backlog @mobile @priority-low
  Scenario: A question answered elsewhere while the user picks a file drops that file
    Given the user is choosing a file for the answer to "Which schema?"
    When another client answers the question
    Then the chosen file is not attached to anything
    And the user is not left with a question that is no longer pending

  # Upstream #25457: a question's half-written answer is let go when the question is resolved elsewhere.
  # Upstream #23617: narrowed to resolved questions; stopping or expiring a turn now recovers edited answers.
  @shared
  Scenario: A question answered elsewhere while its thread is not open lets go of its half-written answer
    Given the user typed an answer and attached a file to "Which database?" without sending
    And the user opened another thread
    When another client answers the question
    Then the typed answer and the file are gone, after a restart too
    And when the agent asks a new question it starts from its suggested answer

  # Upstream #23617: pressing Stop discarded an edited custom answer to a pending question.
  @shared
  Scenario Outline: Stopping or expiring a question recovers an edited custom answer into the thread draft
    Given the thread's ordinary draft reads "also check caching"
    And the user is editing a queued message when the agent asks "Which database?" again
    And the user typed "Use Postgres" as a custom answer to "Which database?" without submitting
    When <ending>
    Then "Use Postgres" is appended to the thread's ordinary draft without disturbing any queued-message edit
    And untouched suggested answers are not copied into the draft

    Examples:
      | ending                          |
      | the user stops the turn         |
      | the turn ends without an answer |

  # Upstream #38005: stopped or expired questions return their attached files to the composer.
  # #3511: the files and review comments held with an answer were dropped with it.
  @shared
  Scenario Outline: A question that ends unanswered here returns its answer's files and review comments to the thread draft
    Given the user typed "Use Postgres" as a custom answer to "Which database?" without submitting
    And the user attached "schema.sql" and a review comment on "src/auth.ts" lines 10 to 14 to that answer
    When <ending>
    Then the thread's draft holds "Use Postgres", "schema.sql" and the review comment on "src/auth.ts" lines 10 to 14
    And the question's answer no longer holds them

    Examples:
      | ending                          |
      | the user stops the turn         |
      | the turn ends without an answer |

  # Upstream #39569: a screenshot still being prepared was lost with the question.
  @backlog @desktop @mobile
  Scenario: A screenshot still being prepared when a question ends goes to the thread draft
    Given the user pasted "screenshot.png" into an answer and it is still being prepared
    When the user stops the turn, or the question expires, and then opens another thread
    Then "screenshot.png" is in the first thread's draft once it is ready
    And an image the draft has no room for is named to the user, and nothing waiting to be sent goes without it

  # #3659: during a queued-message edit an ended answer's review comments showed in the edit.
  @shared
  Scenario Outline: A question that ends unanswered during a queued-message edit returns its files and review comments once the edit ends
    Given the thread's ordinary draft reads "also check caching"
    And the user is editing a queued message when the agent asks "Which database?" again
    And the user typed "Use Postgres" as a custom answer to "Which database?" without submitting
    And the user attached "schema.sql" and a review comment on "src/auth.ts" lines 10 to 14 to that answer
    When <ending>
    Then "Use Postgres" is appended to the thread's ordinary draft without disturbing any queued-message edit
    And the thread's draft holds "Use Postgres", "schema.sql" and the review comment on "src/auth.ts" lines 10 to 14

    Examples:
      | ending                          |
      | the user stops the turn         |
      | the turn ends without an answer |

  @backlog @mobile @priority-high
  Scenario: An answered question stays in the conversation with its answers and files
    Given the user answered "Which schema?" with "use this one" and attached "schema.sql"
    When the user reads the conversation
    Then the question is listed with the answer "use this one"
    And "schema.sql" is listed under the answer and can be opened

  @desktop
  Scenario: A number key picks the option in that place
    Given the user is not typing in the composer
    When the user presses 2
    Then "SQLite" is picked
    When the user is typing an answer and presses 2
    Then "2" is typed into the answer and no option is picked

  @desktop @priority-high
  Scenario: Picking an option of a single-choice question moves on to the next question
    Given the agent asked "Which database?" and "Which cache?" in one request
    When the user picks "Postgres"
    Then "Which cache?" is shown with "Postgres" kept as the first answer

  # Upstream #17364: the move after a pick was still pending when the user moved by hand,
  # and it then skipped or undid that move.
  @desktop @priority-low
  Scenario Outline: Moving by hand right after a pick is not moved again
    Given the agent asked "Which database?", "Which cache?" and "Which queue?" in one request
    When the user picks "Postgres" and at once <moves>
    Then "<shown>" is still shown a moment later

    Examples:
      | moves                                  | shown          |
      | presses Next                           | Which cache?   |
      | goes back to a question already shown  | Which database? |

  @desktop @priority-high
  Scenario: A question that allows several answers waits for the user to move on
    Given the question allows several answers
    Then the user is told "Select one or more options."
    When the user picks "Postgres"
    Then "Which database?" is still shown so "SQLite" can be picked too

  @desktop @priority-high
  Scenario: Several questions are stepped through and answered together
    Given the agent asked "Which database?" and "Which cache?" in one request
    Then the question is marked "1/2" and the user can go on to the next question
    When the user answers both questions
    Then the user can go back to the previous question to change its answer
    And submitting sends both answers to the agent together

  # The web's primary button read "Next question" until the last question and then
  # "Submit answers"; an "Answer" button that stayed off gave no hint a question still waited.
  @desktop @mobile @tui @priority-high
  Scenario: The answer button moves on while a question still waits
    Given the agent asked "Which database?" and "Which cache?" in one request
    When the user types "MySQL" as the answer to "Which database?"
    Then the answer button reads "Next question"
    When the user presses Enter in the answer
    Then "Which cache?" is shown
    And the answer button reads "Submit answers"

  @desktop @mobile @tui @priority-high
  Scenario: The answer button on the last question goes back to one left unanswered
    Given the agent asked "Which database?" and "Which cache?" in one request
    And the user went on to "Which cache?" without answering "Which database?"
    When the user types "Redis" as the answer to "Which cache?"
    Then the answer button reads "Next question"
    When the user presses the answer button
    Then "Which database?" is shown
    And no answer has been sent

  # Upstream #23626: Enter moved past an unanswered question, and the last question could then
  # never be submitted.
  @shared @priority-high
  Scenario: Enter does not move past an unanswered question
    Given the agent asked "Which database?" and "Which cache?" in one request
    And the composer is empty
    When the user presses Enter before answering "Which database?"
    Then "Which database?" is still shown and Next stays unavailable
    When the user picks "Postgres" and then "Redis"
    Then both answers are sent to the agent

  @desktop @priority-high
  Scenario: The first question still unanswered is the one shown
    Given the agent asked "Which database?" and "Which cache?" in one request
    And the user answered "Which database?" and left the thread
    When the user opens the thread again
    Then "Which cache?" is shown

  @backlog @desktop @priority-low
  Scenario: Picking an option after typing an answer gives the typed text back to the draft
    Given the thread's draft reads "unrelated"
    And the user typed "MySQL" as the answer
    When the user picks "Postgres"
    Then the answer is "Postgres"
    And the thread's draft reads "unrelated" followed by "MySQL"

  # Upstream #24331: the typed text vanished from the answer box with no word of where it went.
  @backlog @desktop @priority-low
  Scenario Outline: The user is told when a pick sets typed text aside
    Given <typed>
    When the user picks "Postgres"
    Then the user is <told> "Your typed text was set aside. It will be back in the composer once the question is answered."

    Examples:
      | typed                                  | told     |
      | the user typed "MySQL" as the answer   | told     |
      | the user typed nothing as the answer   | not told |

  @backlog @desktop @priority-low
  Scenario: A file alone answers a question that allows a typed answer
    When the user attaches "schema.sql" and submits without picking or typing anything
    Then the agent receives "schema.sql" as the answer

  @backlog @desktop @priority-low
  Scenario: The questions of one request share the attachment limit
    Given the agent asked "Which database?" and "Which cache?" in one request
    And the answer to "Which database?" already carries the most attachments a message can
    When the user attaches a file to the answer to "Which cache?"
    Then the file is not attached
    And the user is told there are too many attachments

  @desktop
  Scenario: The question is folded away on the desktop to read the conversation
    When the user hides the question and its options
    Then only the question's title stays above the composer
    And number keys pick nothing while it is hidden
    When the user shows the question again
    Then the options and what the user already picked are shown

  @desktop @priority-high
  Scenario: A question asked during a turn still lets the user stop the turn
    Given the agent asked the question while its turn is still running
    Then the user can stop the turn as well as answer the question

  # Upstream #37398: on the phone a long question covered the composer and its Stop.
  @backlog @mobile @priority-high
  Scenario: The phone still offers Stop while a question fills the screen
    Given the agent asked four questions at once while its turn is running
    When the questions are open on the phone and cover the composer
    Then the user can stop the turn without closing the questions first

  @desktop @priority-low
  Scenario: Files cannot be removed from an answer that is on its way
    Given the user typed "use this schema" and attached "schema.sql"
    When the user submits the answer and the agent has not taken it yet
    Then "schema.sql" cannot be removed from the answer
    And the question cannot be dismissed

  @backlog @mobile
  Scenario: A typed answer wins over a picked option on the phone
    Given the user picked "SQLite"
    When the user types "MySQL" and submits
    Then the agent receives "MySQL" as the answer

  @backlog @mobile
  Scenario: Typing an answer lets go of the picked options
    Given the user picked "SQLite"
    When the user types "MySQL"
    Then "SQLite" is no longer shown as picked
    When the user clears the typed answer
    Then no option is shown as picked

  @backlog @mobile
  Scenario: Picking an option on the phone replaces what was typed
    Given the user typed "MySQL" as the answer
    When the user picks "Postgres"
    Then "Postgres" is shown as picked
    And the typed answer is empty

  @mobile
  Scenario: Picking an option again takes it back when a question allows several answers
    Given the question allows several answers
    And the user picked "Postgres" and "SQLite"
    When the user picks "SQLite" again
    Then only "Postgres" is picked

  @mobile
  Scenario: A question that does not allow a typed answer ignores typed text
    Given the question allows only its listed options
    When the user submits without picking an option
    Then nothing is sent

  @mobile @priority-high
  Scenario: Questions in one request are sent only when each has an answer
    Given the agent asked "Which database?" and "Which cache?" in one request
    And the user answered only "Which database?"
    Then the answers cannot be submitted
    When the user answers "Which cache?" too
    Then both answers are sent together

  @backlog @desktop
  Scenario: A thread dropped while answering goes with the answer
    When the user drops the thread "Schema notes" on the composer while answering "Which database?"
    Then the answer to "Which database?" links "Schema notes"
    And the composer's own draft is unchanged

  @backlog-desktop @backlog-mobile @shared
  Scenario: A skill picked in an answer becomes a chip and typing goes on after it
    When the user types "$bro" in the answer to "Which database?" and picks the skill "bro"
    Then the answer shows the skill "bro" as a chip and the skill picker closes
    And what the user types next follows the chip

  # Upstream #22072: folder references work in typed answers too, not in choice-only questions.
  @backlog @desktop
  Scenario: A folder dropped or pasted into a typed answer references its path
    Given the agent asks a question that takes a typed answer
    When the user pastes the folder "/work/shop/src" into the answer
    Then the answer references "/work/shop/src"

  # Upstream #19483: deleted chips returned after the answer moved back to the composer and a reload.
  @backlog @desktop
  Scenario: A chip deleted from a typed answer does not come back
    Given the user typed an answer with the file references "cart.ts" and "auth.ts"
    And deleted "auth.ts" from it
    When the user picks an option, moving the typed answer back to the composer
    And reloads the app
    Then the composer references "cart.ts" and not "auth.ts"

  # Upstream #22874: Submit on a question could be enabled and do nothing while a normal send was
  # blocked, such as with no provider chosen or a send in flight.
  @shared @backlog-desktop @backlog-mobile
  Scenario: An answer is sent while the composer cannot send a message
    Given the agent asked "Which branch?" and the composer cannot send a message because no provider is chosen
    When the user answers "main" and submits
    Then the answer reaches the agent
    But an answer still waits while the connection is lost
  # Upstream #34806: a pending question with no options still showed a placeholder mentioning a
  # selected option.
  @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: A pending question with no options asks the user to type an answer
    Given the agent asks a question with no preset options
    When the user looks at the answer input
    Then its placeholder reads "Type your answer" and does not mention a selected option

  # Upstream #34855: review comment chips added to a pending question answer dropped their file,
  # line range, comment text and diff when submitted.
  @shared @priority-high
  Scenario: Review comments attached to a question answer reach the agent with their full text
    Given the agent is waiting on an answer to a pending question
    And the user adds a review comment on "src/auth.ts" lines 10 to 14 to the answer
    When the user submits the answer
    Then the agent receives the file path, line range, comment text and diff lines of that review comment

  # #3847: the palette offered to remove a chip that a set-aside question was holding.
  @tui
  Scenario: The palette offers to remove a context chip only when there is one to remove
    Given the agent is waiting on an answer to a pending question
    And the user adds a review comment on "src/auth.ts" lines 10 to 14 to the answer
    Then the palette offers "Remove last context chip"
    When the user presses "Esc"
    Then the palette does not offer "Remove last context chip"

  # Upstream #35574: a question answer restored with undo is no longer sent twice.
  @shared @priority-high
  Scenario: Undo restores an answer without leaving a second copy
    Given the user types an answer and chooses an option instead
    When the user restores the text with Undo and submits it
    Then the thread draft no longer contains that answer

  # Upstream #35897: answer history no longer shows provider context from review comments.
  @shared @priority-high
  Scenario: Answer history distinguishes review context from typed text
    Given the user submits a review comment with an answer containing literal XML
    When the user reads the answer in history
    Then the typed XML remains and the provider's context envelope is hidden

  # Upstream #36357: a preview annotation reaches the agent with the answer.
  @mc @shared @backlog-desktop @backlog-mobile @backlog-tui @priority-high
  Scenario: A preview annotation reaches the agent with the answer
    Given the user attaches a preview annotation with a long comment to a free-text answer
    When the user submits the answer
    Then the agent receives the selected element and the complete comment alongside the answer

  # Upstream #33353: pending question text collapsed literal single newlines on both desktop and mobile.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Pending question text preserves literal line breaks
    Given an agent asks a pending question whose prompt contains literal single line breaks
    When the question card is shown on desktop or mobile
    Then the single line breaks are preserved instead of collapsing onto one line

  # Upstream #28388: pressing a digit inside an open dialog, menu, combobox or select while an
  # agent question was pending answered the question behind it.
  @backlog @desktop
  Scenario Outline: Number keys in an open overlay do not answer a pending question
    Given the agent is asking a question with numbered choices
    And focus is inside <overlay>
    When the user presses "1"
    Then the pending question is not answered

    Examples:
      | overlay                |
      | a modal dialog         |
      | an open menu or popup  |
      | a select or combobox   |

  # Upstream #38476: a digit typed into a simulator answered the question waiting in the thread.
  @backlog @desktop
  Scenario: A number typed into a device does not answer a pending question
    Given the agent is asking a question with numbered choices
    And the user is typing into an iOS Simulator or Android Emulator in the Device panel
    When the user types "name2@example.com" on the device
    Then the device receives all of it
    And the question is still waiting for its answer
