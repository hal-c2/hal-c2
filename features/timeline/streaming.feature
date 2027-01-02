# Sources:
#   https://github.com/pingdotgg/t3code/pull/34319
#   https://github.com/pingdotgg/t3code/pull/32371
#   https://github.com/pingdotgg/t3code/pull/38869
#   https://github.com/pingdotgg/t3code/pull/38017
#   https://github.com/pingdotgg/t3code/pull/35739
#   https://github.com/pingdotgg/t3code/pull/35681
#   https://github.com/pingdotgg/t3code/pull/35677
#   https://github.com/pingdotgg/t3code/pull/36420
#   https://github.com/pingdotgg/t3code/pull/33189
#   https://github.com/pingdotgg/t3code/pull/34306
#   https://github.com/pingdotgg/t3code/pull/27419
#   https://github.com/pingdotgg/t3code/pull/27418
#   https://github.com/pingdotgg/t3code/pull/27417
#   https://github.com/pingdotgg/t3code/pull/27420
#   https://github.com/pingdotgg/t3code/pull/27316
#   https://github.com/pingdotgg/t3code/pull/16624
#   https://github.com/pingdotgg/t3code/pull/19334
#   https://github.com/pingdotgg/t3code/pull/19338
#   https://github.com/pingdotgg/t3code/pull/13554
#   https://github.com/pingdotgg/t3code/pull/13551 (the sync status waits 400 ms before it shows)
#   https://github.com/pingdotgg/t3code/pull/13060 (Run a shell command from a reply in the thread terminal)
#   https://github.com/pingdotgg/t3code/pull/13504 (section titles held until their text)
#   https://github.com/pingdotgg/t3code/pull/22783
#   https://github.com/pingdotgg/t3code/pull/21393
#   https://github.com/pingdotgg/t3code/pull/21392
#   apps/server-ex/lib/hal_c2/orchestration/turn_writer.ex (paragraph and turn streaming, flush interval, next queued message)
#   apps/server-ex/lib/hal_c2/projection/timeline.ex (hidden items)
#   packages/contracts/src/orchestrationV2.ts (message.updated, run.created, run.updated, ResponseStreamingMode)
#   apps/web/src/components/settings/SettingsPanels.tsx (Response streaming)
#   apps/web/src/components/chat/MessagesTimeline.tsx (Thinking, Thought, Working for, turn folds, Show full message)
#   apps/web/src/components/chat/MessagesTimeline.logic.ts
#   apps/web/src/components/chat/MessageCopyButton.tsx
#   apps/mobile/src/features/threads/ThreadFeed.tsx (empty conversation placeholder)
#   apps/server-ex/lib/hal_c2/orchestration/applied_model.ex (the model a run's provider ran)
#   apps/web/src/timestampFormat.ts (formatDayAwareTimestamp, formatChatTimestampTooltip)
#   apps/tui/src/timeline.ts (Worked for, You stopped after, running turn stays expanded)
#   apps/tui/src/orchestrationV2Adapter.ts (Thinking)
#   apps/tui/src/components/MessagesTimeline.tsx
#   apps/tui/src/components/WorkingIndicator.tsx
#   packages/shared/src/orchestrationTiming.ts (when the working timer counts from, duration wording)
#   packages/shared/src/chatMessages.ts (how long a message the user sent may be before it is shortened)
#   apps/mobile/src/lib/threadActivity.ts (which turns fold and what stays outside the fold)
#   apps/server-ex/lib/hal_c2/web/socket.ex (stream snapshot after a reconnect, resync, unknown MC)
#   apps/server-ex/lib/hal_c2/web/protocol.ex (stream shape by environment)
#   apps/desktop-qt/src/native/ThreadStore.cpp (reload, retrying a thread its MC stopped sending)
#   apps/desktop-qt/src/native/TimelineModel.cpp (the thread's cursor, a catch-up applied whole)
#   apps/server-ex/lib/hal_c2/streams/server.ex (resuming from an offset, a catch-up in several parts)
#   https://github.com/pingdotgg/t3code/pull/23679
#   https://github.com/pingdotgg/t3code/pull/28285
#   https://github.com/pingdotgg/t3code/pull/28610
#   https://github.com/pingdotgg/t3code/pull/29166
#   https://github.com/pingdotgg/t3code/pull/29680
#   https://github.com/pingdotgg/t3code/pull/28221
#   https://github.com/pingdotgg/t3code/pull/33706
#   https://github.com/pingdotgg/t3code/pull/33994
#   https://github.com/pingdotgg/t3code/pull/34182
#   https://github.com/pingdotgg/t3code/pull/33900
#   https://github.com/pingdotgg/t3code/pull/35008

Feature: Streaming the agent's reply
  While a turn runs, the agent's text and reasoning arrive as they are written. When the
  turn settles, its work folds away so the conversation reads as a list of answers.

  Background:
    Given a connected environment with the project "shop"
    And the user is looking at a thread in "shop"

  @mc
  Scenario: Paragraph streaming writes whole paragraphs as they finish
    Given the project streams responses by paragraph
    When the agent writes a reply of three paragraphs
    Then each paragraph appears once it is finished
    And an unfinished code block is held back until it closes

  # A section title is an ATX heading or a line of only bold text. It is held until the text
  # under it arrives, so a title never sits alone while the paragraph below it is written.
  @mc @priority-high
  Scenario: A section title in paragraph streaming waits for the text under it
    Given the project streams responses by paragraph
    When the agent writes a section title and pauses before its paragraph
    Then the title does not appear on its own
    And the title appears with the first lines of its paragraph

  @mc @priority-high
  Scenario: A held section title appears when the turn ends
    Given the project streams responses by paragraph
    When the agent writes a section title and then finishes the turn
    Then the title appears

  @mc
  Scenario: Turn streaming holds the reply until the turn reaches a boundary
    Given the project streams responses by turn
    When the agent writes a reply
    Then no reply text appears until the agent finishes writing it
    And tool calls and plans still appear as they happen

  # TUI: implemented in apps/tui/src/orchestrationV2Adapter.ts
  @shared
  Scenario: Reasoning shows while it is written
    Given the agent is reasoning before it answers
    When the reasoning is streaming
    Then the reasoning is labelled "Thinking"

  # The web's row (MessagesTimeline.tsx, remarkThoughtPreview).
  @shared
  Scenario: Finished reasoning is labelled by what was thought
    Given the agent is reasoning before it answers
    When the reasoning is finished
    Then the reasoning is labelled "The cart total needs"

  # A picture reads as its description (remarkThoughtPreview).
  @shared
  Scenario: Reasoning written in Markdown is labelled by its words alone
    Given the agent reasoned in Markdown
    Then the reasoning is labelled "Checking the cart total a chart"

  @shared @backlog-desktop @backlog-mobile
  Scenario: Opened reasoning keeps its newest text in view while it streams
    Given the user opened the agent's reasoning while it is still being written
    When more reasoning arrives
    Then the reasoning box stays scrolled to the newest text without animating
    When the user scrolls up inside the reasoning box
    Then it stays where the user put it as more reasoning arrives
    When the user scrolls back to its end
    Then it follows the newest text again

  # TUI: implemented in apps/tui/src/components/WorkingIndicator.tsx
  @shared
  Scenario: A running turn shows how long the agent has been working
    When the agent has been working for 12 seconds
    Then the thread says the agent is working
    And the elapsed time keeps counting

  # Legacy: packages/shared/src/orchestrationTiming.ts (deriveActiveWorkStartedAt: requestedAt floor)
  @desktop @mobile @tui
  Scenario: The working time counts from the message while the agent is still starting up
    Given the user sent a message and the agent's session is still starting
    When the agent has not yet begun the turn
    Then the thread says the agent is working
    And the elapsed time counts from when the message was sent
    And it does not disappear and come back when the agent begins

  # Legacy: packages/shared/src/orchestrationTiming.ts (formatDuration)
  @desktop @mobile @tui
  Scenario Outline: A duration is written in hours, minutes and seconds, leaving out empty steps
    When the thread shows a duration of <duration>
    Then it reads "<shown>"

    Examples:
      | duration          | shown   |
      | 340 milliseconds  | 340ms   |
      | 4.26 seconds      | 4.3s    |
      | 38 seconds        | 38s     |
      | 2 minutes         | 2m      |
      | 62 seconds        | 1m 2s   |
      | 1 hour 5 seconds  | 1h 5s   |

  # Upstream #27316: a whole number of seconds under ten read "Worked for 7.0s".
  @shared @priority-low
  Scenario Outline: A duration under ten seconds drops a trailing zero
    When the thread shows a duration of <duration>
    Then it reads "<shown>"

    Examples:
      | duration     | shown |
      | 7 seconds    | 7s    |
      | 7.4 seconds  | 7.4s  |

  # TUI: implemented in apps/tui/src/timeline.ts
  @shared
  Scenario: A finished turn folds its work behind how long it took
    Given the agent ran four tool calls and then answered
    When the turn completes after 2 minutes
    Then the tool calls fold behind "Worked for 2m"
    And the answer stays visible

  # Upstream #29166: opening the folded work at the bottom of the timeline kept the timeline at the
  # bottom and pushed the heading out of view.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Opening folded work keeps its heading where it was
    Given the user is at the bottom of the timeline
    When the user opens "Worked for 2m"
    Then the "Worked for 2m" heading stays where it was
    And the work opens below it

  # Upstream #21393: the phone left the agent's progress notes beside the final answer.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Progress notes fold with the work and the final answer stays
    Given the agent wrote two progress notes between its tool calls and then answered
    When the turn completes
    Then the progress notes fold with the tool calls
    And only the final answer stays visible

  # Upstream #21392: what a finished turn changed showed only in review.
  @backlog @mobile
  Scenario: A finished turn's row says how much it changed
    Given a turn added 12 lines and removed 3 and folded behind "Worked for 2m"
    Then the "Worked for 2m" row also reads "+12 -3"
    When the user taps "+12 -3"
    Then the review of that turn opens
    But tapping the rest of the row opens the folded work

  # TUI: implemented in apps/tui/src/timeline.ts
  @shared
  Scenario: A folded turn can be opened and closed again
    Given a finished turn is folded behind "Worked for 2m"
    When the user opens the folded work
    Then its tool calls are shown
    When the user closes it again
    Then the tool calls fold away

  # TUI: implemented in apps/tui/src/timeline.ts
  @shared
  Scenario Outline: A stopped turn says who stopped it
    Given the user interrupted a turn <when>
    When the turn settles
    Then its work folds behind "<label>"

    Examples:
      | when                   | label                     |
      | after 40 seconds       | You stopped after 40s     |
      | before it did any work | You stopped this response |

  # The MC says "Stopped by the provider", or the provider's reason, when nobody asked for it.
  @shared @backlog-desktop @backlog-mobile
  Scenario Outline: A turn the provider stopped by itself does not say the user did
    Given the provider stopped a turn by itself after 40 seconds, <reason>
    When the turn settles
    Then its work folds behind "<label>"

    Examples:
      | reason                      | label                                                 |
      | giving no reason            | Stopped by the provider after 40s                     |
      | saying "Turn limit reached" | Stopped by the provider after 40s: Turn limit reached |

  # Upstream #22783: each steer splits a finished turn's folded work; the first fold says how
  # long the whole turn took and opens only the work before the first steer.
  @shared @backlog-desktop @backlog-mobile
  Scenario: The work before the first steer folds behind the whole turn's time
    Given the agent ran two tool calls, the user steered, and the agent ran three more and answered
    When the turn completes after 2 minutes
    Then the first two tool calls fold behind "Worked for 2m" above the steer
    And the three later tool calls fold behind a "Continued for" row below the steer

  # Upstream #38869: work a background subagent did after the turn ended was added to the turn's
  # time.
  @backlog @shared @priority-low
  Scenario: Work a background subagent does after the turn is left out of the turn's time
    Given a turn finished after 2 minutes with a background subagent still running
    When the subagent starts another task five minutes later
    Then the turn still reads "Worked for 2m"
    And a "Continued for" time in that turn does not grow either

  # Upstream #22783: a steer's "Continued for" row opens only the work done after that steer.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Opening a steer's fold shows only the work after that steer
    Given a finished turn with two steers, each followed by its own "Continued for" row
    When the user opens the second steer's "Continued for" row
    Then only the work done after the second steer is shown

  # Upstream #22783: a steer that arrives before any output splits nothing.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A steer sent before the agent did any work splits nothing
    Given the user steered before the agent produced any output
    When the turn completes
    Then the turn's work folds behind one "Worked for" row

  @shared
  Scenario: A turn interrupted in this session stays open
    Given the user interrupted the running turn a moment ago
    When the turn settles
    Then its work stays expanded so the user can see where it stopped

  # TUI: implemented in apps/tui/src/components/MessagesTimeline.tsx
  @shared
  Scenario: A long message can be expanded and collapsed
    Given a message longer than the preview length
    When the user shows the full message
    Then the whole message is shown
    When the user shows less
    Then the message returns to its preview

  # Legacy: packages/shared/src/chatMessages.ts (shouldCollapseUserMessage)
  @desktop @tui
  Scenario Outline: A message the user sent is shortened only when it is long
    Given the user sent a message of <message>
    When the user looks at it in the conversation
    Then it is <shown>

    Examples:
      | message                           | shown               |
      | 600 characters on one line        | shown in full       |
      | 601 characters on one line        | shortened           |
      | 8 short lines                     | shown in full       |
      | 9 short lines                     | shortened           |
      | only spaces and blank lines       | shown in full       |

  # Upstream #16624: the length is measured on the text the user sees, not the hidden markup.
  @desktop @tui @backlog-desktop @priority-low
  Scenario Outline: A short message with references is measured by what it shows
    Given the user sent a 200 character message holding <reference>
    When the user looks at it in the conversation
    Then it is shown in full

    Examples:
      | reference                                                     |
      | a quote of a long earlier reply, shown by its label           |
      | a link with a 700 character address, shown by its text        |

  @shared
  Scenario: The user copies an assistant reply
    Given the agent has answered
    When the user copies the reply
    Then the reply's markdown is on the clipboard

  # TUI: its keys act on the chosen message. Phone: a message's actions always show.
  @desktop
  Scenario: The user copies a reply with the keyboard
    Given the agent has answered
    When the user copies the reply with the keyboard
    Then the reply's markdown is on the clipboard

  @desktop
  Scenario: A copied reply confirms itself beside its copy button for a moment
    Given the agent has answered
    When the user copies the reply
    Then the copy button shows that the reply was copied
    And that confirmation goes away after about a second

  @desktop
  Scenario: A reply that cannot be copied says why beside its copy button
    Given the agent has answered
    And the clipboard refuses the copy
    When the user copies the reply
    Then the user sees a "Failed to copy" message beside the copy button with the reason

  # New models keep landing behind the same alias, so the pick alone does not say which model
  # answered. The provider names the model it ran (the run's appliedModel); a settled turn's
  # meta shows it when it says more than the pick: an alias's version, or another model.
  @shared
  Scenario: A settled turn names the model that answered it
    Given the agent answered a turn picked as "opus" that ran on "claude-opus-5-5[1m]"
    Then the reply says "claude-opus-5-5" answered it

  @shared
  Scenario: A turn that ran on the model picked names no other
    Given the agent answered a turn picked as "claude-sonnet-5-5" that ran on "claude-sonnet-5-5"
    Then the reply names no model that answered it

  # Upstream #23679: a failed copy showed only "Failed to copy" for a second, never the reason.
  @backlog @desktop
  Scenario Outline: A failed copy is reported as an error the user can read
    Given the clipboard refuses the copy
    When the user copies <what>
    Then the user sees an error notification with the clipboard's reason
    And it stays for the usual time unless the user dismisses it

    Examples:
      | what                        |
      | a message                   |
      | a file's path from the diff |

  # The Run action sits beside Copy on a shell block the agent wrote. It sends the command to
  # the thread's terminal, the same path a project script takes, and leaves the project's
  # selected script alone.
  @shared
  Scenario: A complete shell command in a reply runs in the thread's terminal
    Given the agent's reply has a single-line shell command in a code block
    When the user runs the command from its code block
    Then the command runs in the thread's terminal in the thread's folder
    And the project's selected script is not changed

  @shared
  Scenario Outline: A code block that is not one complete shell command offers no run
    Given the agent's reply has <block> in a code block
    Then the code block offers no run action

    Examples:
      | block                                             |
      | a shell command still streaming                   |
      | a shell command that spans several lines          |
      | an empty shell block                              |
      | a shell command ending in a backslash             |
      | a Python snippet                                  |

  @desktop
  Scenario: A reply that finished with no text says so
    Given the agent's turn ended with a reply that has no text
    Then the reply reads "(empty response)"

  @mobile
  Scenario: A thread with no conversation yet suggests what to ask
    Given a thread has no messages and no work has started
    When the user opens it
    Then it says there is no conversation yet
    And it suggests asking the agent to inspect the repository, run a command or continue the thread

  @desktop
  Scenario: A reply still being written is not called empty
    Given the agent has started a reply and written nothing yet
    Then the reply shows no text and no "(empty response)"

  # Upstream #27420: every visible row of the timeline redrew on each streamed update, not
  # just the streaming one (210 history row renders before, 0 after; 32 timeline renders across 30
  # updates before, at most 3 after).
  # Upstream #27419: same change as #27420.
  @backlog @shared @priority-low
  Scenario: A streaming reply redraws only its own row
    Given the thread shows earlier turns above a reply that is streaming
    When 30 updates of the reply arrive
    Then no earlier row of the timeline is drawn again
    And the timeline itself is laid out again at most 3 times

  # Upstream #27417: each streamed update parsed and drew the whole reply again, so a long reply got
  # slower with every update (465 paragraph renders before, 30 after, for 30 updates).
  @backlog @shared @priority-low
  Scenario: A streaming reply draws again only its last block
    Given a streaming reply has finished 10 paragraphs
    When 30 updates add to its last paragraph
    Then the 10 finished paragraphs are not parsed or drawn again
    And once the reply finishes it is shown whole

  # Upstream #28285: a list item's code block whose closing fence sat at the line start was cut
  # early while streaming, so the reply jumped when it finished.
  @backlog @shared @priority-low
  Scenario: A streaming reply shows a list item's code block as the finished reply will
    Given a streaming reply has a list item whose code block is closed by a fence at the line start
    When text after the fence streams in
    Then the reply is shown as it will be once finished
    And it does not change its layout when the turn ends

  # Upstream #38017: two headings of the same name were told apart only once the reply had finished, so
  # a link to the second one led nowhere until then.
  @backlog @shared @priority-low
  Scenario: A link to a repeated heading works while the reply is still being written
    Given a reply still being written has two headings "Setup" and the link "Second setup" to the second one
    When the user follows "Second setup"
    Then the second "Setup" heading is brought into view

  # Upstream #27418: the git actions panel redrew with its menus on every streamed update.
  @backlog @shared @priority-low
  Scenario: The git actions do not redraw while a reply streams
    Given a reply is streaming in the thread
    When updates of the reply arrive
    Then the thread's git actions are not drawn again

  @shared
  Scenario: Only a turn's last reply carries its time and actions
    Given the agent commented, ran a tool call and then answered
    Then neither message shows its time and actions while the agent works
    When the turn completes after 2 minutes
    And the user opens the folded work
    Then only the answer shows its time and actions

  # Upstream #28610: the reply written just before a running command had no time on hover until the
  # whole response ended; the latest finished reply showed its time while the turn went on.
  # Upstream #29680: reverted it as a timeline change that had shipped without a UI review, so the
  # passing scenario above stands.
  @dropped @desktop
  Scenario: A finished reply shows its time on hover while the turn runs a command
    Given the agent wrote a reply and then started a command that is still running
    When the user holds the pointer over the reply
    Then the reply shows the time it was written
    And it offers no copy or fork until the turn completes

  @shared
  Scenario Outline: A message says when it was sent, in the time format the user chose
    Given this device's "timestampFormat" is set to "<format>"
    When the user sent a message today at 9:05 in the morning
    Then the message is stamped "<stamp>"

    Examples:
      | format  | stamp   |
      | locale  | 9:05 AM |
      | 12-hour | 9:05 AM |
      | 24-hour | 09:05   |

  # Upstream #33189: the phone showed only the time on messages from earlier days.
  @shared
  Scenario Outline: A message from an earlier day also says which day it was sent
    When the user sent a message <when> at 9:05 in the morning
    Then the message is stamped "<stamp>"
    And its full time reads "<full>"

    Examples:
      | when                 | stamp                | full                              |
      | yesterday            | yesterday at 9:05 AM | 9:05 AM, 22nd September 2026      |
      | on September 20      | 9/20 9:05 AM         | 9:05 AM, 20th September 2026      |
      | on December 30, 2025 | 12/30/2025 9:05 AM   | 9:05 AM, 30th December 2025       |

  # Upstream #32371: after the system's time zone changed, times stayed in the old one until the app was started again.
  @shared @backlog @priority-low
  Scenario: Times follow a change of the system's time zone
    Given the client is running in New York's time zone and shows a message stamped "11:45 PM"
    When the system's time zone changes to Bangkok's and the user opens the thread again
    Then that message is stamped "11:45 AM", with its date as it is in Bangkok
    And a message sent after the change is stamped in Bangkok's time
    And other times the client shows, such as when a snooze or a usage limit ends, follow it too

  @shared
  Scenario: A reply that finishes while the connection is down is caught up
    Given the agent is writing a reply
    And the MC drops the connection
    When the agent finishes the reply while the shell is disconnected
    And the shell reconnects to the MC
    Then the whole reply is shown
    And the rows shown before are kept
    And the MC sends only what the client lacks

  @shared
  Scenario: A catch-up cut off part-way is not applied twice
    Given the agent is writing a reply
    And the agent finishes the reply while the MC cannot be reached
    When the MC is back and the connection drops again part-way through the catch-up
    Then the whole reply is shown
    And the rows shown before are kept
    And the client asked again from where it was

  @shared
  Scenario: A thread that falls behind is caught up from the MC
    Given the agent is writing a reply
    When the agent writes more than the shell has read
    And the MC tells the shell to resync the thread
    Then the whole reply is shown
    And the rows shown before are kept

  @shared
  Scenario: A thread whose MC leaves the cluster says so until the MC returns
    Given the user is looking at a thread on another MC of the cluster
    And the agent has answered "Use the tax table."
    When that MC leaves the cluster
    Then the thread says its MC cannot be reached
    And the answer "Use the tax table." is still shown
    When that MC rejoins the cluster
    Then the thread follows its MC again
    And the answer "Use the tax table." is still shown

  # MCs join only by clustering; the scenario above is the one way to another machine.
  @dropped @shared
  Scenario: A thread on an environment the MC is linked to says so while the link is down
    Given the user is looking at a thread on an environment the MC is linked to
    And the agent has answered "Deploy when green."
    When that environment becomes unreachable
    Then the thread says its MC cannot be reached
    And the answer "Deploy when green." is still shown
    When that environment is reachable again
    Then the thread follows its MC again
    And the answer "Deploy when green." is still shown

  # A running thread always has events to catch up on when it opens, so its sync is set for a few
  # frames even when nothing is missing. Showing that for every open is the flicker to avoid.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A catch-up that ends within 400 milliseconds shows no sync status
    Given the user opens a thread that is running
    When the thread catches up within 400 milliseconds
    Then no sync status is shown
    And the tasks row stays visible

  @shared @priority-low @backlog-desktop @backlog-mobile
  Scenario: A sync status that has appeared stays for at least 400 milliseconds
    Given the thread's sync status has just appeared
    When the catch-up ends 100 milliseconds later
    Then the sync status is still shown
    And it goes away once 400 milliseconds have passed since it appeared

  # Upstream #13554: the desktop keeps running threads subscribed in the background, so
  # opening one is already caught up and shows no sync status.
  @desktop @backlog @priority-high
  Scenario: A running thread the desktop has been following is already caught up when opened
    Given the desktop has been following a running thread in the background
    When the user opens that thread
    Then no sync status is shown

  @desktop
  Scenario: Retrying follows the thread again once its MC sends it
    Given the agent has answered "The cart has tax."
    When the MC stops sending the thread
    Then the thread says its MC cannot be reached
    When the user retries the thread
    Then the thread is still unreachable
    When the MC can send the thread again
    And the user retries the thread
    Then the thread follows its MC again
    And the answer "The cart has tax." is still shown

  # The phone folds a settled turn behind how long it took, but not every turn and not everything in it.
  @mobile @backlog-mobile
  Scenario: A turn that failed is not folded
    Given the agent ran three tool calls and the turn then failed
    When the turn settles
    Then the three tool calls are shown one row each
    And the failure is shown after them
    And no "Worked for" row hides them

  @shared @backlog-desktop @backlog-mobile
  Scenario: A subagent resumed by a later turn leaves each turn its own fold
    Given the first turn started a subagent and answered
    When the second turn resumes that subagent and answers
    Then the thread reads the first prompt, its "Worked for" row and its answer
    And then the second prompt, its own "Worked for" row and its answer
    And the subagent's card stays in the first turn's fold

  @mobile @backlog-mobile
  Scenario: A fold keeps the first and last replies and any notice in view
    Given a turn in which the agent wrote a first reply, ran tool calls, wrote a reply in the middle and wrote a final reply
    And a notice from an automation arrived during the turn
    When the turn completes
    Then the tool calls and the reply in the middle fold behind "Worked for"
    And the first reply, the final reply and the notice stay shown

  @mobile
  Scenario: A turn that only compacted the context has nothing to fold
    Given the only work in a finished turn is a context compaction
    When the turn settles
    Then the compaction is shown on its own
    And no "Worked for" row is added

  @mobile
  Scenario: A turn that is still streaming a reply is not folded
    Given the run has ended but its last reply is still arriving
    Then the turn's work is shown
    When the reply is complete
    Then the turn's work folds behind how long it took

  # Upstream #28221: a paragraph the agent finished stayed hidden until the next one began, so a
  # pause in a long turn left the last finished paragraph unseen.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A finished paragraph shows once the agent pauses
    Given the agent has written a paragraph and stopped writing mid-turn
    When about 800 milliseconds pass with nothing new
    Then the paragraph is shown while the turn is still running

  # Upstream #33706: with Suggest next prompt on, a turn that took a steered message never showed
  # its suggestion, because the cancelled queued run was taken as the latest.
  @backlog @mc @desktop
  Scenario: A turn that took a steer still offers its next-prompt suggestion
    Given suggestions for the next prompt are on
    And the user steered a queued message into the running turn
    When the turn finishes and the provider suggests a next prompt
    Then the suggestion is offered, also after a reload and on another client

  # Upstream #33994: durations with minutes always show seconds, "12m 0s" instead of "12m".
  # Dropped: HAL-C2 leaves empty steps out of a duration ("2m"); see the duration outline above.
  @dropped @shared
  Scenario: A whole number of minutes shows zero seconds
    When the thread shows a duration of 12 minutes
    Then it reads "12m 0s"
  # Upstream #34182: a reply with no text whose run rendered an HTML preview or an MCP app was
  # also shown as "(empty response)", so a success looked like a failure.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A reply with no text is not called empty when its run shows a rendered result
    Given the agent's run rendered a page preview and ended with a reply that has no text
    Then the reply shows no "(empty response)"
    And a reply with no text in a run that rendered nothing still reads "(empty response)"

  # Upstream #33900: a screen reader heard only a turn's status, so a long turn was silent
  # between "Working" and "Done". A per-device setting picks how much of the turn is read.
  @backlog @desktop @mobile
  Scenario Outline: A screen reader hears as much of a running turn as the user chose
    Given a screen reader is running and screen reader announcements are set to "<level>"
    When the agent finishes a message, keeps working, and runs "git status"
    Then the screen reader reads <read>
    And it never reads the agent's reasoning, nor the reply that closes the turn

    Examples:
      | level               | read                                               |
      | Status only         | only the turn's status, as today                   |
      | Status and messages | the status and the finished message                |
      | Everything          | the status, the finished message and "Running git" |
  # Upstream #34319: the phone folds a long message by the same rule.
  # Upstream #34306: a message folded on its length in text, so "Show full message" could reveal
  # only a few more lines.
  @backlog @shared
  Scenario: A message folds only when showing it in full at least doubles it
    Given a message that is taller than the folded height but less than twice it
    Then the message is shown in full, with no "Show full message"
    But a message at least twice the folded height is folded

  # Upstream #34319: folding a message again from its end left the reader somewhere else in the thread.
  @backlog @desktop @mobile
  Scenario: Showing less of a long message keeps what follows it in place
    Given the user showed a long message in full and scrolled to its end
    When the user shows less
    Then what came after the message stays where it was on screen
    And "Show full message" is where "Show less" was
  # Upstream #35008: while a run was starting its provider (such as booting Claude CLI or MCP
  # registration), clients showed "Thinking" before any provider turn existed.
  @shared @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: A starting run says Starting with the provider name until the provider opens its turn
    Given a thread run is starting or running on Claude and its active attempt has no provider turn yet
    When the user views the live run row on desktop or mobile
    Then the row says "Starting Claude" (or "Starting" when no provider session is known) instead of "Thinking"
    And as soon as the provider emits its first turn update, the label changes to "Thinking"
    And runs still preparing a workspace keep showing workspace setup instead

  # Upstream #35677: collapsed reasoning previews no longer split an emoji.
  @backlog @shared @priority-low
  Scenario: A shortened thought ends before a split emoji
    When the cutoff in a collapsed reasoning preview falls inside an emoji
    Then the preview stops just before the emoji

  # Upstream #35681: long screen-reader announcements keep emoji whole at the cutoff.
  @backlog @desktop @mobile @priority-low
  Scenario: Shortened announcements end on whole characters
    When a screen reader announcement would cut an emoji at the message or step limit
    Then the announcement ends before that emoji

  # Upstream #35739: screen readers at Everything hear context compaction start.
  @backlog @desktop @mobile
  Scenario: Everything announces compaction as it starts
    Given the user chose Everything for screen reader announcements
    When context compaction begins
    Then the screen reader announces "Compacting context"

  # Upstream #36420: working time follows the MC's clock.
  @backlog-desktop @backlog-mobile @mc @shared @priority-high
  Scenario: Working time follows the MC's clock
    Given the client's clock is an hour behind the MC
    When a turn has been running for thirty seconds on the MC
    Then the thread shows thirty seconds of work and keeps counting
