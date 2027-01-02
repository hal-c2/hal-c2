# Sources:
#   https://github.com/pingdotgg/t3code/pull/29383
#   https://github.com/pingdotgg/t3code/pull/38683
#   https://github.com/pingdotgg/t3code/pull/36637
#   https://github.com/pingdotgg/t3code/pull/33418
#   https://github.com/pingdotgg/t3code/pull/27287
#   https://github.com/pingdotgg/t3code/pull/23171
#   https://github.com/pingdotgg/t3code/pull/19822
#   https://github.com/pingdotgg/t3code/pull/26835
#   https://github.com/pingdotgg/t3code/pull/27483
#   https://github.com/pingdotgg/t3code/pull/29606
#   docs/user/thread-sidebar.md (Rename, Regenerate title, agent-managed metadata)
#   apps/web/src/hooks/useRenameThread.ts
#   apps/mobile/src/features/threads/thread-title-rename.ts (empty refused, unchanged title sends nothing)
#   apps/web/src/components/threadActionMenu.logic.ts (Rename thread, Regenerate title)
#   apps/web/src/components/Sidebar.tsx (bulk Regenerate titles, rename toasts, double-click rename in place)
#   apps/tui/src/commands.ts (Rename thread)
#   apps/tui/src/components/ThreadOverlays.tsx
#   packages/contracts/src/orchestrationV2.ts (thread.metadata.update, thread.title.regeneration.complete, thread.metadata-updated)
#   apps/server-ex/lib/hal_c2/orchestration.ex (metadata.update, title generation)
#   apps/desktop-qt/src/native/WorkspaceController.cpp (the header's rename)
#   apps/mobile/src/lib/projectThreadStartTurn.ts (the title a task has before one is generated)
#   apps/web/src/components/ChatView.tsx (the title a new thread has before one is generated)
#   https://github.com/pingdotgg/t3code/pull/34723
#   https://github.com/pingdotgg/t3code/pull/35174
#   https://github.com/pingdotgg/t3code/pull/31418

Feature: Thread titles
  Threads get a title from their first message. The user or the agent can rename a
  thread or ask for a fresh title.

  Background:
    Given a connected environment with the thread "Fix login" in the project "shop"

  @tui
  Scenario: Renaming a thread
    When the user renames "Fix login" to "Fix OAuth login"
    Then the thread is listed as "Fix OAuth login"
    And every connected client shows the new title

  @desktop @mobile @priority-high
  Scenario: Renaming a thread from the desktop and phone
    When the user renames "Fix login" to "Fix OAuth login"
    Then the thread is listed as "Fix OAuth login"

  @desktop @mobile @tui
  Scenario: A thread title cannot be empty
    When the user renames "Fix login" to an empty title
    Then the title stays "Fix login"
    And the user is told "Thread title cannot be empty"

  @backlog @mobile
  Scenario: Renaming a thread to the title it already has changes nothing
    When the user renames "Fix login" to " Fix login "
    Then the title stays "Fix login"
    And nothing is sent to the environment

  @desktop @mobile
  Scenario: A rename that the environment rejects keeps the old title
    Given the environment rejects the rename
    When the user renames "Fix login" to "Fix OAuth login"
    Then the title stays "Fix login"
    And the user is told "Failed to rename thread"

  # Upstream #38683: a fork renamed before its first message took that message as its title.
  @mc @shared @backlog
  Scenario Outline: A name given to a fork or side chat before its first message is kept
    Given the user opened <thread> of "Fix login" and has sent nothing in it
    When the user renames it to "Try passkeys" and sends its first message
    Then it is still titled "Try passkeys" once the turn has finished
    But one that was not renamed is titled from its first message

    Examples:
      | thread      |
      | a fork      |
      | a side chat |

  @backlog @desktop
  Scenario: Double-clicking a thread in the list renames it in place
    When the user double-clicks "Fix login" in the thread list
    Then its title becomes editable in the list
    When the user types "Fix OAuth login" and presses Enter
    Then the thread is listed as "Fix OAuth login"

  @backlog @desktop
  Scenario: Escape leaves the title as it was when renaming in the list
    Given the user is renaming "Fix login" in the thread list
    When the user types "Fix OAuth login" and presses Escape
    Then the thread is listed as "Fix login"

  @backlog @desktop
  Scenario: Clicking away from an in-place rename keeps the new title
    Given the user is renaming "Fix login" in the thread list
    When the user types "Fix OAuth login" and clicks elsewhere
    Then the thread is listed as "Fix OAuth login"

  # Upstream #23171: an untouched rename in the header wrote back the title it started from over
  # a newer one set elsewhere.
  @shared @backlog-desktop @backlog-mobile
  Scenario Outline: Leaving an untouched rename keeps a title that changed meanwhile
    Given the user started renaming "New thread" in the header
    And the thread was renamed to "Fix login redirect" on another device
    When the user <leaves> without typing
    Then the thread keeps the title "Fix login redirect"

    Examples:
      | leaves         |
      | clicks away    |
      | presses Enter  |

  @backlog @desktop
  Scenario: Renaming a thread to the title it already has sends nothing
    Given the user is renaming "Fix login" in the thread list
    When the user presses Enter without changing the title
    Then the environment receives no change
    And the user is told nothing

  @backlog @desktop @priority-low
  Scenario: A double-click with a modifier key does not start a rename
    When the user double-clicks "Fix login" in the thread list while holding Shift
    Then its title does not become editable

  @mc
  Scenario: The first message gives the thread a title
    Given a new thread titled "New thread"
    When the user sends "The login page loops after OAuth callback"
    Then the thread gets a generated title describing the login loop

  @mc
  Scenario: Title generation retries before giving up
    Given the title generator fails twice and then succeeds
    When the user sends the first message of a new thread
    Then the thread gets the generated title
    And no error is shown to the user

  @mc
  Scenario: A generated placeholder title is ignored
    Given the title generator answers "New thread"
    When the user sends the first message of a new thread
    Then the thread keeps its previous title

  # Upstream #27483: a generated title longer than 120 characters was cut through an emoji.
  @mc @priority-low
  Scenario: A long generated title is cut before an emoji, not through it
    Given the title generator answers a title longer than 120 characters with an emoji where it is cut
    When the user sends the first message of a new thread
    Then the thread's title is cut before the emoji and ends in "..."

  @mc
  Scenario: Regenerating a title from the conversation
    Given "Fix login" has a conversation about rate limiting
    When the user asks for a new title
    Then the thread gets a title describing rate limiting

  @mc
  Scenario: Regenerating a title that comes out the same ends the regeneration
    Given the title generator answers "Fix login"
    When the user asks for a new title
    Then the thread keeps the title "Fix login"
    And the thread is no longer marked as regenerating

  @mc
  Scenario: Regenerating the title of an empty conversation does nothing
    Given the thread has no messages
    When the user asks for a new title
    Then the thread keeps its title
    And the thread is no longer marked as regenerating

  @shared @backlog-desktop @backlog-mobile
  Scenario Outline: A title that could not be made is told from one that was kept
    Given the user asked for a new title for "Fix login"
    When the MC <outcome>
    Then the user is told "<told>"
    And the thread is still listed as "Fix login"

    Examples:
      | outcome                | told                                                         |
      | could not make a title | Failed to regenerate thread title: the MC could not make one |
      | made the same title    | Title unchanged: “Fix login”.                                |

  # Upstream #29606: the title writer was started in the removed worktree and failed as if
  # Codex were not installed, so the title never changed.
  @mc
  Scenario: Regenerating the title of a thread whose worktree was cleaned up
    Given "Fix login" has a conversation about rate limiting
    And its worktree was removed by storage cleanup
    When the user asks for a new title
    Then the thread gets a title describing rate limiting

  @desktop @mobile
  Scenario: The title cannot be regenerated twice at once
    Given a new title is already being generated for "Fix login"
    When the user opens the thread menu
    Then regenerating the title is unavailable and shows it is in progress

  # Upstream #26835: on the phone, only the closed menu showed that a title was regenerating.
  @backlog @mobile @priority-low
  Scenario: A thread's row shows while its title is regenerating
    When the user asks for a new title for "Fix login" from its menu
    Then the row of "Fix login" shows that its title is being regenerated
    And it shows the new title once the regeneration ends

  # Upstream #29383: on the desktop a title being regenerated was dimmed as if it were disabled.
  @backlog @desktop @priority-low
  Scenario: The desktop's thread list shows which title is being regenerated
    When the user asks for a new title for "Fix login" from the thread list
    Then the row of "Fix login" shows work under way on its title, not a title that is disabled
    And a screen reader is told its title is being regenerated
    And the row goes back to normal when the regeneration ends, also when the title stays the same

  @desktop @mobile
  Scenario: The title cannot be regenerated on an environment that needs an update
    Given the environment does not support title regeneration
    When the user opens the thread menu
    Then regenerating the title is unavailable

  @desktop
  Scenario: Regenerating titles for several threads
    Given the user has selected three threads, one of which is already regenerating
    When the user regenerates titles for the selection
    Then titles are regenerated for the two eligible threads

  @mc
  Scenario: The agent renames the thread it is working in
    Given the agent is working in "Fix login"
    When the agent renames its thread to "Fix OAuth callback loop"
    Then the thread is listed as "Fix OAuth callback loop"

  @mc
  Scenario: A rename that races a worktree move is rejected
    Given the thread's worktree changed after the client last saw it
    When a client updates the thread expecting the old worktree
    Then the update is rejected with "the thread's worktree changed"

  @backlog @mobile
  Scenario Outline: A task started from the phone is titled from what the user wrote until a better title arrives
    When the user starts a task on the phone with <first message>
    Then the thread is first listed as "<title>"

    Examples:
      | first message                              | title             |
      | "  Fix\n the parser  "                      | Fix the parser    |
      | only a space                               | New thread        |
      | only the photo "photo.png"                 | Image: photo.png  |

  @backlog @mobile @priority-low
  Scenario: A task that starts from a cited reply is titled from the cited words
    Given the user cited "Keep the cache shared.\nRetry!" from an earlier reply
    When the user starts a task on the phone with that citation and no comment
    Then the thread is first listed as "Keep the cache shared. Retry!"

  @backlog @desktop
  Scenario Outline: A thread started without words is first titled after what the user sent
    When the user starts a thread with no text and <sent>
    Then the thread is first listed as "<title>"

    Examples:
      | sent                                               | title                 |
      | the image "cart.png"                               | Image: cart.png       |
      | the file "report.pdf"                              | File: report.pdf      |
      | the image "cart.png" and the file "report.pdf"     | Image: cart.png       |
      | an excerpt of lines 3 to 5 of "Terminal 1"         | Terminal 1 lines 3-5  |
      | nothing but spaces                                 | New thread            |

  @backlog @desktop
  Scenario Outline: A thread started from a comment or an annotation alone is titled after it
    When the user starts a thread with no text and <sent>
    Then the thread is first titled after <named>

    Examples:
      | sent                                  | named                                        |
      | a comment on lines of "src/cart.ts"   | that comment's file and lines, after "Review:" |
      | an annotation of a page in the preview | that annotation's label                      |

  @backlog @desktop
  Scenario: A first title is made of the message's words, not its link markup
    When the user starts a thread with "fix" followed by a reference to "src/cart.ts" and a cited reply
    Then the thread's first title holds the words and the cited text without link markup
    And the citation is sent as written

  # Upstream #19822: an image-first task on the phone showed reference markup in its first title.
  @backlog @mobile @priority-low
  Scenario: A task started from the phone with an image is first titled from its words
    When the user starts a task on the phone with the image "cart.png" and "why is the total wrong"
    Then the thread is first listed as "why is the total wrong"
    And the title holds no reference markup

  @backlog @mobile @priority-low
  Scenario: A first title is cut short when a comment makes it long
    Given the user cited "Keep the cache shared.\nRetry!" from an earlier reply
    When the user starts a task on the phone with that citation and a comment
    Then the thread is first listed with the cited words and the start of the comment, cut short and ending in "..."

  # Upstream #33418: generated titles repeated the project's name, which the sidebar already shows.
  @mc
  Scenario: A generated thread title leaves out the project's name
    Given the project "FireForge" has a thread about source mode and patches
    When the thread's title is generated
    Then the title does not contain "FireForge"
  # Upstream #27287: double-clicking an inactive thread in the sidebar opened it and stole focus to its composer.
  @backlog @desktop
  Scenario: Double-clicking another thread in the sidebar renames it instead of focusing its composer
    Given "Fix login" is not the currently open thread
    When the user double-clicks "Fix login" in the sidebar
    Then the inline rename field stays focused instead of focus moving to the composer
  # Upstream #34723: when a first message referenced another thread, title generation copied the
  # referenced thread's title instead of titling what the user asked to do.
  @backlog @mc @priority-low
  Scenario: Title generation titles the user's request rather than copying a referenced thread's title
    Given a user starts a new thread referencing an earlier thread titled "Refactor auth" and asking "Write release notes for this"
    When the MC generates a title for the new thread
    Then the generated title describes writing release notes rather than repeating "Refactor auth"
  # Upstream #35174: an untouched inline rename in the sidebar overwrote a newer title that
  # arrived while the rename field was open.
  @backlog @desktop
  Scenario Outline: Leaving an untouched thread-list rename keeps a title that changed meanwhile
    Given the user started renaming "Fix the login redirect" in the thread list
    And the thread was renamed to "Fix login redirect" while the field was open
    When the user <leaves> without typing
    Then the thread keeps the title "Fix login redirect"

    Examples:
      | leaves        |
      | presses Enter |
      | tabs away     |

  # Upstream #31418: manually regenerating a thread title gave no feedback when the title stayed
  # unchanged or failed; clients now report renamed, kept, and failed outcomes.
  @backlog @shared
  Scenario: Regenerating thread titles reports kept titles, failures, and bulk summaries
    When the user manually regenerates a thread title on desktop and the model keeps the same title
    Then a "Title kept" toast is shown
    When title regeneration fails for one thread
    Then an error toast or mobile alert reports the failure reason
    When bulk title regeneration fails for 2 of 2 selected threads on desktop
    Then a single summary toast reports "Failed to regenerate 2 of 2 thread titles"

  # Upstream #36637: regenerate titles on fresh run forks.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A new fork can regenerate its title from inherited conversation
    Given a fork has inherited messages and no follow-up yet
    When the user regenerates its title
    Then the title uses the conversation up to the fork point
