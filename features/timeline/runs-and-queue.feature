# Sources:
#   https://github.com/pingdotgg/t3code/pull/39229
#   https://github.com/pingdotgg/t3code/pull/39024
#   https://github.com/pingdotgg/t3code/pull/37419
#   https://github.com/pingdotgg/t3code/pull/39283
#   https://github.com/pingdotgg/t3code/pull/32407
#   https://github.com/pingdotgg/t3code/pull/39501
#   https://github.com/pingdotgg/t3code/pull/34501
#   https://github.com/pingdotgg/t3code/pull/34649
#   https://github.com/pingdotgg/t3code/pull/24861
#   https://github.com/pingdotgg/t3code/pull/27305
#   https://github.com/pingdotgg/t3code/pull/27377
#   https://github.com/pingdotgg/t3code/pull/27324
#   https://github.com/pingdotgg/t3code/pull/27373
#   https://github.com/pingdotgg/t3code/pull/27306
#   https://github.com/pingdotgg/t3code/pull/27372
#   https://github.com/pingdotgg/t3code/pull/26769
#   https://github.com/pingdotgg/t3code/pull/23723
#   https://github.com/pingdotgg/t3code/pull/20054
#   https://github.com/pingdotgg/t3code/pull/23135
#   https://github.com/pingdotgg/t3code/pull/23814
#   https://github.com/pingdotgg/t3code/pull/20299
#   https://github.com/pingdotgg/t3code/pull/21417
#   https://github.com/pingdotgg/t3code/pull/21474
#   https://github.com/pingdotgg/t3code/pull/21483
#   https://github.com/pingdotgg/t3code/pull/18919
#   https://github.com/pingdotgg/t3code/pull/22052
#   https://github.com/pingdotgg/t3code/pull/21499
#   https://github.com/pingdotgg/t3code/pull/19849
#   https://github.com/pingdotgg/t3code/pull/17539
#   https://github.com/pingdotgg/t3code/pull/17945
#   https://github.com/pingdotgg/t3code/pull/17761
#   https://github.com/pingdotgg/t3code/pull/17764
#   https://github.com/pingdotgg/t3code/pull/2829
#   https://github.com/pingdotgg/t3code/pull/22638
#   https://github.com/pingdotgg/t3code/pull/25238
#   https://github.com/pingdotgg/t3code/pull/25401
#   https://github.com/pingdotgg/t3code/pull/25830
#   docs/user/composer.md (Queued messages, Follow-up behavior)
#   docs/user/updating.md (Continue threads after restarts)
#   packages/contracts/src/orchestrationV2.ts (message.dispatch, run.interrupt, queue.resume, queued-run.reorder, queued-run.cancel, queued-run.edit, queued-message.promote-to-steer, provider-session.detach, run.created, run.updated, run_interrupt_request, run_interrupt_result)
#   apps/server-ex/lib/hal_c2/orchestration.ex (queueing, steering, restart, interrupt, detach)
#   apps/server-ex/lib/hal_c2/orchestration/recovery.ex (settle at boot, Continue where you left off)
#   apps/server-ex/lib/hal_c2/orchestration/turn_writer.ex (next queued message starts)
#   apps/server-ex/lib/hal_c2/projection/timeline.ex (cancelled queued messages and superseded interrupts hidden)
#   apps/web/src/components/chat/QueuedRunsControl.tsx
#   apps/web/src/components/ChatView.tsx (waiting on background tasks, Stop)
#   apps/web/src/components/chat/MessagesTimeline.tsx (Queued, Steer markers, Interrupt requested, Run interrupted, Superseded attempt, Partial output retained)
#   apps/web/src/components/chat/ThreadErrorBanner.tsx
#   apps/web/src/components/chat/UsageLimitRecoveryBanner.tsx
#   apps/web/src/components/chat/ProviderStatusBanner.tsx
#   apps/web/src/components/chat/ContextWindowMeter.tsx
#   apps/web/src/components/chat/ContextWindowMeter.logic.ts
#   apps/web/src/lib/contextWindow.ts (live report, stored report, compaction fallback)
#   apps/web/src/components/chat/ComposerBannerStack.tsx (several notices above the composer)
#   apps/tui/src/contextWindow.ts
#   apps/tui/src/components/ChatView.tsx (interrupt)
#   apps/desktop-qt/src/native/ThreadStore.cpp (a sent image's signed address, asked for again once it expires)
#   apps/desktop-qt/src/native/TimelineModel.cpp (sent files listed by name, kind and size)
#   apps/mobile/src/features/threads/ThreadFeed.tsx (sent file, video and unknown attachments)
#   apps/mobile/src/features/threads/ThreadFeed.tsx (a message not yet acknowledged shows Pending)
#   https://github.com/pingdotgg/t3code/pull/25002
#   https://github.com/pingdotgg/t3code/pull/27383
#   https://github.com/pingdotgg/t3code/pull/30369
#   https://github.com/pingdotgg/t3code/pull/24336
#   https://github.com/pingdotgg/t3code/pull/28810
#   https://github.com/pingdotgg/t3code/pull/23590

Feature: Runs, interruptions and the queue
  A turn runs until it finishes, fails or the user stops it. Messages sent meanwhile
  wait in a queue or steer the running turn, and problems are explained where they happen.

  Background:
    Given a connected environment with the project "shop"
    And the user is looking at a thread in "shop"

  # TUI: implemented in apps/tui/src/components/ChatView.tsx
  @mc
  Scenario: The user interrupts the running turn
    Given the agent is working
    When the user interrupts the turn
    Then the turn stops
    And the timeline marks the run as interrupted

  # Upstream #25830: a stopped run read as a failure.
  @backlog @shared @priority-low
  Scenario: A run the user or an agent stopped is not shown as a failure
    Given the run was stopped by the user, a goal, a steer or the agent that delegated it
    When the user looks at the timeline
    Then "Run interrupted" is shown as a stop, not as an error

  @mc
  Scenario: A message sent while the agent works waits its turn
    Given the agent is working
    When the user queues "also update the changelog"
    Then the message is queued at position 1
    And it starts when the running turn ends

  @mc
  Scenario Outline: Steering reaches the running turn when the provider allows it
    Given the agent is working on <provider>
    When the user steers with "use the new API"
    Then the message <outcome>

    Examples:
      | provider | outcome                           |
      | Codex    | joins the running turn            |
      | Claude   | joins the running turn            |
      | OpenCode | joins the running turn            |
      | Grok     | is queued behind the running turn |

  @mc
  Scenario: Restarting puts the new message first
    Given the agent is working and one message is queued
    When the user sends "stop, do this instead" as a restart
    Then the running turn is interrupted
    And "stop, do this instead" runs before the queued message

  @mc
  Scenario Outline: The user manages the queue
    Given the agent is working and "A" and "B" are queued
    When the user <action>
    Then the queue holds <queue>

    Examples:
      | action                         | queue                 |
      | moves "B" above "A"            | "B" then "A"          |
      | removes "A" from the queue     | "B"                   |
      | edits "A" to read "A, briefly" | "A, briefly" then "B" |

  @mc
  Scenario: A queued message is promoted to steer the running turn
    Given the agent is working on Codex and "A" is queued
    When the user sends "A" as a steer instead
    Then "A" joins the running turn
    And the queue is empty

  # Upstream #21417: the phone marks sent steer and queued messages like the desktop, as muted
  # text beside the time, not tappable pills.
  # Since upstream #21474 a message that waited in the queue carries no marker; see the replacement below.
  @shared @priority-high
  Scenario Outline: A sent message says how it reached the agent
    When the user's message was <how>
    Then the message is marked "<marker>"

    # The terminal client already follows the replacement below.
    @backlog-tui
    Examples:
      | how                           | marker                        |
      | queued behind the active turn | Queued behind the active turn |

    Examples:
      | how                                  | marker                                                    |
      | sent as a steer                      | Steered the active turn                                   |
      | queued and later promoted to a steer | Originally queued, then promoted to steer the active turn |

  # Upstream #21474: a sent message that had waited in the queue carries no marker; steers and
  # queued messages promoted to steers keep theirs. Replaces the scenario above once the clients
  # carry it.
  @shared @priority-high
  Scenario Outline: A sent message is marked only when it steered the agent
    When the user's message was <how>
    Then the message is <marked>

    # The desktop and the phone still mark a queued message.
    @backlog-desktop @backlog-mobile
    Examples:
      | how                           | marked     |
      | queued behind the active turn | not marked |

    Examples:
      | how                                  | marked                                                              |
      | sent as a steer                      | marked "Steered the active turn"                                    |
      | queued and later promoted to a steer | marked "Originally queued, then promoted to steer the active turn" |

  # The MC says when a provider holds a steer its running turn has not read yet.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A steer the agent has not read yet says it is waiting
    Given the provider took the user's steer but the running turn has not read it
    Then the message is marked as waiting for the agent to read it
    And once the agent reads it the message is marked "Steered the active turn"

  @shared @priority-high
  Scenario: A reply that finished before a steer stays the turn's answer
    Given the agent finished its reply
    When the user's steer restarts the run before the turn closed
    Then the finished reply stays visible as the turn's answer
    And it is not folded away as partial output

  @shared @priority-high
  Scenario: A reply cut off by a steer is folded as cut off
    Given the agent is in the middle of its reply
    When the user's steer restarts the run
    Then what the agent had written is folded under "Cut off by a steer"

  # Only a steer marks the run it interrupts; a crash, an MC restart or an imported
  # thread that stopped mid-reply leaves the reply interrupted with no mark.
  @shared @priority-high
  Scenario: A reply that stopped without a steer is not folded as cut off
    Given the agent is in the middle of its reply
    When the run ends interrupted without a steer
    Then what the agent had written is not folded as cut off

  @shared @backlog-desktop @backlog-mobile
  Scenario: A queued run that starts after a steer shows in a thread with only recent history loaded
    Given a thread with only its recent history loaded has a queued follow-up
    And a steer sent after it ran first
    When the queued follow-up starts
    Then its message and the agent's work appear in the thread
    And they are still there after a reload

  @backlog @mobile @priority-high
  Scenario: A message the MC has not acknowledged yet is marked as pending
    Given the user sent a message that the MC has not yet acknowledged
    When the user reads the thread
    Then the message's time reads "Pending"
    When the MC acknowledges the message
    Then the message shows the time it was sent

  @shared @priority-high
  Scenario: A sent message shows its images
    When the user sent the image "cart.png" with a message
    Then the message shows the image "cart.png" from its MC

  # Upstream #26769: a message of only images showed the prompt the agent receives for it
  # ("[User attached one or more files without additional text. ...]") as if the user had typed it.
  @backlog-desktop @backlog-mobile @shared @mobile @priority-high
  Scenario Outline: A message of only images shows the images, not the agent's prompt
    Given the user sent <images> with no text
    Then the message shows <shown> without a text bubble behind them
    And the prompt the agent received for them shows nowhere: not in the message, its queue preview or find in thread

    Examples:
      | images                                | shown                                   |
      | "cart.png"                            | "cart.png" at a fixed height            |
      | "cart.png" and "checkout.png"         | both images side by side in one collage |
      | "cart.png" with the ultrathink effort | "cart.png" at a fixed height            |

  # Upstream #27383: titles, search, the minimap, a queued edit and prompt links still used the
  # prompt the agent receives for a message of only images.
  @shared @mobile
  Scenario Outline: The prompt for a message of only images is not taken for the user's words
    Given the user sent "cart.png" with no text
    Then <place> does not use the prompt the agent received for it

    @backlog-desktop @backlog-mobile
    Examples:
      | place                        |
      | the thread's generated title |

    # The terminal client has none of these yet.
    @backlog
    Examples:
      | place                                 |
      | the thread's regenerated title        |
      | a search across threads               |
      | the timeline's overview               |
      | a link copied to the message's prompt |

  # Upstream #27383: editing a queued message of only images opened with the agent's prompt in it.
  @backlog-desktop @backlog-mobile @shared @mobile
  Scenario: Editing a queued message of only images starts with no text
    Given the user queued "cart.png" with no text and the ultrathink effort
    When the user edits the queued message
    Then the editor holds only the ultrathink prefix and "cart.png"
    And saving it with no words keeps it a message of only "cart.png" with the ultrathink effort

  @shared @priority-high
  Scenario: An image is still shown after its address stops working
    Given the user sent the image "cart.png" with a message
    And the message shows the image "cart.png" from its MC
    When more than an hour passes
    Then the message shows the image "cart.png" from a new address

  @shared @priority-high
  Scenario: A sent file shows its name, kind and size
    When the user sent the file "report.pdf" of 2 MB with a message
    Then the message shows "report.pdf" with its kind and size

  @backlog @mobile
  Scenario: A sent file can be shared out by long pressing it
    Given the user sent the file "report.pdf" with a message
    When the user long presses "report.pdf" in the message
    Then the system share sheet offers "report.pdf"

  @backlog @mobile
  Scenario: A sent file that cannot be fetched says so
    Given the user sent the file "report.pdf" with a message
    And "My MacBook" no longer has "report.pdf"
    When the user opens "report.pdf" from the message
    Then the user is told the attachment could not be opened and why

  @backlog @mobile
  Scenario: A sent video is shown as a video that plays on request
    When the user sent the video "demo.mp4" with a message
    Then the message shows "demo.mp4" as a video
    When the user opens it
    Then the video plays

  # Upstream #27372: macOS and Windows give ".ts" files a video type, so a TypeScript file showed as
  # a black video player.
  @shared @mobile @backlog-desktop @backlog-mobile
  Scenario Outline: A TypeScript file is not taken for a video
    When the user sent "clamp.ts" with the type "<type>"
    Then the message shows "clamp.ts" as a code file with a text preview
    And a sent "demo.mp4" still shows as a video

    Examples:
      | type                    |
      | video/mp2t              |
      | video/vnd.dlna.mpeg-tts |

  # Upstream #27306: images and videos sent with words were squeezed into the text bubble
  # as small thumbnails, unlike the same media sent alone.
  # Upstream #27373: same change as #27306.
  @shared @mobile @backlog-desktop @backlog-mobile
  Scenario Outline: Images and videos sent with text sit above the text bubble
    When the user sent <media> with the text "Here is the bug"
    Then <shown> above the bubble holding "Here is the bug"
    And files sent with the text stay inline in the bubble

    Examples:
      | media                         | shown                                                     |
      | "cart.png"                    | "cart.png" shows at a fixed height in its own proportions |
      | "cart.png" and "checkout.png" | both images show as one collage                           |
      | "demo.mp4"                    | "demo.mp4" shows as a video of its own                    |

  # Upstream #27324: a file sent without words was a bubble around a name chip.
  # Upstream #27373: same change as #27324.
  @shared @mobile @backlog-desktop @backlog-mobile
  Scenario: A file sent without text shows as a file card
    When the user sent "report.pdf" of 2 MB with no text
    Then the message shows a card for "report.pdf" with its icon, name, type and size and no text bubble
    And the card opens the file's preview and offers to download it
    And a file sent with text still shows inline in its bubble

  # Upstream #27377: a few attachments still showed as a bubble around a label or in confusing states.
  @shared @mobile @backlog-desktop @backlog-mobile
  Scenario Outline: An attachment sent on its own takes the shape of what it is
    When the user sent <attachment> with no text
    Then the message shows <shown>

    Examples:
      | attachment                             | shown                                                              |
      | a long paste that became an attachment | it as "Pasted text", not its file name                             |
      | a voice note                           | the voice note in a bubble of its own                              |
      | a snapshot taken with the desktop      | the snapshot in its own proportions, rounded like other images     |
      | "report.pdf" that is still uploading   | "Sending…" on the card where its type and size go, without buttons |

  # Upstream #27377: images or videos sent without words could not be copied.
  @shared @mobile @backlog-desktop @backlog-mobile
  Scenario: Copying a message of only images attaches them again when pasted
    Given the user sent "cart.png" with no text
    When the user copies the message and pastes it into the composer
    Then the composer attaches "cart.png"

  # Upstream #27305: two steers in a row each repeated their label with a full message gap
  # between them, so the follow-up did not read as part of the same thought.
  # Upstream #27373: same change as #27305.
  @shared @mobile @backlog-desktop @backlog-mobile
  Scenario: Messages the user sends back to back sit together under one steer label
    Given the user steered the running turn twice in a row
    Then the two messages sit close together as one burst
    And only the first carries the "Steer" label
    And each message keeps its own time and actions

  # Upstream #27305
  @shared @mobile @backlog-desktop @backlog-mobile
  Scenario Outline: A message from someone else breaks the user's burst
    Given the user sent a message, then <other>, then another message
    Then the user's two messages are spaced apart as separate messages

    Examples:
      | other                  |
      | the agent replied      |
      | an automation sent one |

  @shared @backlog-mobile @priority-low
  Scenario: A sent attachment of a kind this client does not know is listed by name only
    Given the message carries an attachment of a kind a newer environment added
    Then the message lists the attachment by its name
    And there is nothing to open

  # MCs join only by clustering, and a cluster hands the address to the member that signed it.
  @dropped @shared
  Scenario: An image sent in a linked environment is loaded from that environment
    Given the user is looking at a thread on an environment the MC is linked to
    When the user sent the image "cart.png" with a message
    Then the message shows the image "cart.png" from the linked environment

  @mc
  Scenario: After a restart the queue waits for the user
    Given two messages were queued when the MC restarted
    Then the queue is held and the messages are kept
    When the user resumes the queue
    Then the first queued message starts

  @mc
  Scenario: A turn that was running when the MC stopped is settled
    Given the agent was working when the MC stopped
    When the MC starts again
    Then the turn is marked interrupted
    And the thread is not shown as still working

  @mc
  Scenario Outline: A thread continues after a restart only when the project asks for it
    Given the agent was working when the MC stopped
    And continuing threads after restarts is <setting>
    When the MC starts again
    Then <outcome>

    Examples:
      | setting | outcome                                          |
      | on      | the agent is sent "Continue where you left off." |
      | off     | the thread waits for the user                    |

  @mc
  Scenario: The provider stops while a turn is starting
    When the provider exits before the turn starts
    Then the run fails with "The provider stopped while starting the turn."

  @desktop @priority-high
  Scenario Outline: A finished turn that left work running says what it is waiting on
    Given the turn has finished and left <tasks> running in the background
    Then the thread says "<notice>"
    And it names each task by its description
    And the user can stop them from that notice

    Examples:
      | tasks                              | notice                        |
      | the task "watch tests"             | Waiting on background task    |
      | the tasks "watch tests" and "lint" | Waiting on 2 background tasks |

  # Upstream #39501: three messages to one subagent read as waiting on three subagents.
  @backlog @mc @shared
  Scenario: Several follow-ups to one subagent count as one subagent waited on
    Given the agent sent three follow-ups to the same subagent and ended its turn
    Then the thread says it waits on one subagent and names it once
    But two subagents with the same title count as two

  # Upstream #20054: a long task description hid the links to the subagents' threads.
  @backlog @desktop @priority-low
  Scenario: A long background task description keeps its subagent links in reach
    Given the turn has finished and left a subagent running with a long description
    Then the notice shows the description below its title
    And the link to the subagent's thread is still shown
    And Stop stays beside the notice's title

  # Upstream #30369: a finished background command's notice cut its label at 79 characters and could
  # keep half an emoji, in the timeline row, the phone's work log and a delegated task's question wake.
  @backlog @mc @shared @priority-low
  Scenario: A finished background work notice is cut before an emoji, not through it
    Given a background command whose label is 100 characters with an emoji at the 79th
    When the command finishes after its turn ended
    Then the thread's notice quotes the label cut before the emoji and ending in "…"

  # Upstream #32407: when background work ended together with different outcomes, the notice gave
  # all of it the worst one, so tests that passed were said to have failed.
  @backlog @mc @shared
  Scenario Outline: A notice for background work that ended together gives each its own outcome
    Given <work> ended together after the turn
    Then the thread's notice reads "<notice>"

    Examples:
      | work                                                      | notice                                                                          |
      | "npm test" with exit 0 and "npm run lint" with exit 1     | Command "npm test" finished (exit 0) and command "npm run lint" failed (exit 1) |
      | four subagents, one of which failed                       | 1 subagent failed and 3 finished                                                |
      | four subagents, all of which failed                       | 4 subagents failed                                                              |

  @desktop @priority-low
  Scenario: Background work is not announced while a turn is running
    Given a turn is running and has started background tasks
    Then the thread shows no notice about background work
    And stopping the turn is the way to stop them

  # Upstream #24336: earlier turns' background tasks stay visible during a follow-up turn, while
  # the bar's Stop button stays disabled because the running turn owns interruption.
  @backlog @desktop @priority-high
  Scenario: Background work from an earlier turn stays visible while a follow-up turn runs
    Given a background command started in turn 1 is still running
    And turn 2 is now running in the thread
    Then the thread still shows the notice for turn 1's background work
    And the background-work bar's Stop button is disabled while turn 2 is running

  # Upstream #23814: a command the MC had finished still showed as running from the client's
  # saved copy of the thread, and Stop did not clear it.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Stop clears commands the MC already finished
    Given the client's saved copy of "Fix checkout" shows "npm test" running
    And the MC finished "npm test" long ago
    When the user presses Stop in "Fix checkout"
    Then "npm test" shows as finished, also after the app is reopened
    And work that is still running stays shown as running

  # Upstream #25002: Stop came back as soon as the environment accepted, while the work still ran,
  # so it looked as if the stop had failed. It now waits for the stopped work, for up to 10 seconds.
  @desktop @mobile @backlog-mobile @priority-high
  Scenario: Stopping background work stays pending until that work ends
    Given the turn has finished and left the task "watch tests" running
    When the user stops the background work and the environment accepts
    Then the stop shows "Stopping..." and cannot be pressed while "watch tests" is still running
    When "watch tests" is still running 10 seconds later
    Then the user can ask to stop it again

  # Upstream #25002: only the work the stop was asked for keeps it pending.
  @desktop @mobile @backlog-mobile @priority-high
  Scenario: Work started after a stop does not keep it pending
    Given the turn has finished and left the task "watch tests" running
    When the user stops the background work and the environment accepts
    And the task "lint" starts in the background
    And "watch tests" ends
    Then the notice offers Stop for "lint"

  # Upstream #22052: a thread can be stopped without knowing which run is active.
  @desktop @priority-high
  Scenario: Background work left by a turn that is not loaded can still be stopped
    Given an earlier turn left the task "watch tests" running
    And that turn is older than the part of the thread the client has loaded
    When the user stops the thread
    Then "watch tests" is stopped

  @desktop
  Scenario: Background work that cannot be stopped says why
    Given the turn has finished and left the task "watch tests" running
    And the environment rejects the stop
    When the user stops the background work
    Then the thread shows the reason as its error
    And the notice about "watch tests" stays

  @shared @priority-high
  Scenario: The user dismisses a thread's error
    Given the thread shows the error "Rate limited"
    When the user dismisses the error
    Then the error is hidden for this thread
    And a different error on the same thread is still shown

  # Upstream #37419: dismissing an error hid every later failure with the same text.
  @shared @priority-high
  Scenario: A later run that fails the same way shows its error again
    Given the thread shows the error "Rate limited"
    And the user dismisses the error
    When a later run of the thread fails with "Rate limited"
    Then the thread shows "Rate limited" as its error

  # A failed run's error goes once a later run succeeds.
  @shared @priority-high
  Scenario: A later run that succeeds does not bring a dismissed error back
    Given the thread shows the error "Rate limited"
    And the user dismisses the error
    When a later run of the thread completes
    Then the thread shows no error

  # Upstream #21483: a structured thread error filled the banner with its raw JSON.
  @backlog @shared @priority-low
  Scenario: A structured thread error reads as its message
    Given the thread's error is a payload whose message is "Your request was blocked"
    When the user looks at the thread's error
    Then the error reads "Your request was blocked"
    And the user can open the full error to read the whole payload

  @shared @priority-high
  Scenario: A usage limit is one warning line naming when to retry
    Given the provider stopped the turn at its usage limit, resetting at the top of an hour
    Then the timeline shows one warning line naming when to retry

  @shared @backlog-desktop @backlog-mobile
  Scenario Outline: A usage limit can resume the thread when it resets
    Given the thread stopped because the provider's usage limit was reached
    And the limit resets at 3 pm
    When the user <action>
    Then <outcome>

    Examples:
      | action                     | outcome                                  |
      | chooses to resume at reset | the thread continues at 3 pm             |
      | cancels the auto-resume    | the thread waits for the user after 3 pm |

  # The MC reports contextUsage on the thread's provider thread; the clients draw it as a meter behind the "Context window indicator" setting.
  @shared @priority-high
  Scenario Outline: The thread shows how full the context window is
    Given the agent has used 144,000 tokens <of>
    Then the context window reads "<reading>"

    Examples:
      | of                        | reading         |
      | of a 200,000 token window | 72% · 144k/200k |
      | of an unknown window      | 144k used       |

  # Upstream #17539: counts just under a million rounded up inside the thousands and read "1000k".
  @shared @priority-low
  Scenario Outline: A context count that rounds up to a million reads as a million
    Given the agent has used <tokens> tokens of an unknown window
    Then the context window reads "<reading>"

    Examples:
      | tokens    | reading   |
      | 999,499   | 999k used |
      | 999,500   | 1m used   |
      | 1,000,000 | 1m used   |
  # Upstream #23723: the diff's compact counts had the same rollover and read "+1000k", and "1000m" below a billion.
  @desktop @tui @backlog-desktop @priority-low
  Scenario Outline: A diff count that rounds up to the next unit reads in that unit
    Given a diff adds <lines> lines
    Then its summary and file row read "<reading>"

    Examples:
      | lines         | reading |
      | 999,499       | +999k   |
      | 999,500       | +1m     |
      | 999,950,000   | +1b     |


  @desktop
  Scenario: The context window reading is shown only when its setting is on
    Given the context window meter setting is off
    When the agent has used 144,000 tokens of a 200,000 token window
    Then the thread shows no context window reading
    When the user turns the context window meter setting on
    Then the context window reads "72% · 144k/200k"

  @desktop @priority-low
  Scenario Outline: A context window under a tenth full is read to one decimal
    Given the agent has used <used> tokens of a 200,000 token window
    Then the context window is "<percent>" full

    Examples:
      | used    | percent |
      | 5,000   | 2.5%    |
      | 4,000   | 2%      |
      | 25,000  | 13%     |

  @desktop
  Scenario: A context window more than nine tenths full is flagged
    Given the agent has used 184,000 tokens of a 200,000 token window
    Then the context window reading is marked as nearly full

  # Legacy: apps/web/src/lib/contextWindow.ts (deriveLatestContextWindowSnapshot)
  @backlog @desktop
  Scenario: The context window follows the provider's live report during a turn
    Given the thread's last compaction left 40,000 tokens in context
    And the provider's last stored report says 90,000 of 200,000 tokens
    When the provider reports 120,000 of 200,000 tokens while a turn runs
    Then the context window reads "60% · 120k/200k"

  # Legacy: apps/web/src/lib/contextWindow.ts (deriveLatestContextWindowSnapshot)
  @backlog @desktop
  Scenario: The context window falls back to the provider's last stored report
    Given the thread's last compaction left 40,000 tokens in context
    And the provider's last stored report says 90,000 of 200,000 tokens
    And no turn is running
    Then the context window reads "45% · 90k/200k"

  # Legacy: apps/web/src/lib/contextWindow.ts (compaction item fallback)
  @backlog @desktop
  Scenario: With no report from the provider the context window reads what the last compaction left
    Given the provider has reported no context usage for the thread
    And the thread's last compaction left 40,000 tokens in context
    Then the context window reads "40k used"
    And the window's size is not known

  # Upstream #39024: the meter kept the count from before a compaction until the next turn.
  @backlog @desktop @mobile
  Scenario Outline: The context window follows a compaction newer than the last usage report
    Given the provider last reported 180,000 of 200,000 tokens in context
    When a compaction finishes after that report and <what it says>
    Then the context window <reads>

    Examples:
      | what it says                          | reads                                       |
      | says 40,000 tokens are left           | reads 40k of 200k used                      |
      | does not say how many tokens are left | shows no count until the next turn's report |

  @desktop
  Scenario: The context window's details show what the thread has processed and cost
    Given the agent has used 144,000 tokens of a 200,000 token window
    And the thread has processed 1,200,000 tokens in all at a cost of 0.42 US dollars
    When the user opens the context window's details
    Then the details show "Total processed" as 1.2m and "Cost" as "USD 0.42"
    And a thread whose provider reports no cost shows no cost

  @backlog @desktop @priority-low
  Scenario Outline: The context window's details say when the provider compacts on its own
    Given the thread runs on a model named "Sonnet" that compacts its context automatically
    And the provider <reports>
    When the user opens the context window's details
    Then the details say "<message>"

    Examples:
      | reports                                    | message                                                |
      | says it compacts at 160,000 tokens         | Compacts automatically at 160,000 tokens.              |
      | does not say when it compacts              | Context for Sonnet compacts automatically when needed. |

  @backlog @desktop @priority-high
  Scenario: The conversation is compacted from the context window's details
    Given the thread's provider can compact a conversation on request
    When the user chooses "Compact context" in the context window's details
    Then the provider is asked to compact the conversation
    And a provider that cannot compact on request is not offered "Compact context"

  @backlog @desktop
  Scenario Outline: Compacting from the context window's details waits until the thread is free
    Given the thread's provider can compact a conversation on request
    And <busy>
    When the user opens the context window's details
    Then "Compact context" cannot be chosen and says "Compacting is unavailable right now"

    Examples:
      | busy                                         |
      | the agent is working on a turn               |
      | an approval is waiting for the user          |
      | a question is waiting for the user           |
      | a proposed plan is waiting for the user      |
      | the environment cannot be reached            |
      | the thread's worktree is still being prepared |

  @backlog @desktop
  Scenario Outline: Compacting says why it cannot be offered at all
    Given <state>
    When the user looks at the control that compacts the conversation
    Then it cannot be chosen and says "<reason>"

    Examples:
      | state                                                    | reason                                      |
      | the draft has no project yet                             | Choose a project before compacting          |
      | the thread's provider cannot compact on request          | Compaction is unavailable for this provider |
      | the thread holds no message other than "/compact" itself | Compacting is unavailable right now         |

  @backlog @desktop
  Scenario Outline: Coming back to a long Claude conversation offers to continue with less context
    Given a Claude thread with <tokens> tokens in its context window that was last active <ago> ago
    When the user opens the thread
    Then the offer "Resume with less context" is <shown>

    Examples:
      | tokens  | ago        | shown                                          |
      | 100,000 | 70 minutes | shown, saying how many tokens come from earlier |
      | 99,999  | 3 hours    | not shown                                      |
      | 400,000 | 69 minutes | not shown                                      |

  @backlog @desktop @priority-low
  Scenario: A usage limit leaves the tokens the offer to continue with less context counts
    Given a Claude thread with 244,541 tokens in its context window whose last turn a usage limit stopped 3 hours ago
    When the user opens the thread
    Then the offer "Resume with less context" is shown, saying that 244,541 tokens come from earlier

  @backlog @desktop @priority-low
  Scenario: Only Claude threads are offered to continue with less context
    Given a Codex thread with 400,000 tokens in its context window that was last active 3 hours ago
    When the user opens the thread
    Then the offer "Resume with less context" is not shown

  @backlog @desktop
  Scenario Outline: The offer to continue with less context waits while the thread is busy
    Given a Claude thread that would be offered "Resume with less context"
    And <busy>
    Then the offer is not shown

    Examples:
      | busy                               |
      | the agent is working on a turn     |
      | a question is waiting for the user |

  @backlog @desktop @priority-high
  Scenario: Compacting from the offer compacts the conversation
    Given a Claude thread shows the offer "Resume with less context"
    When the user chooses "Compact"
    Then Claude is asked to compact the conversation

  @backlog @desktop @priority-low
  Scenario: Keeping the full history puts the offer away until the conversation moves on
    Given the Claude threads "Cart totals" and "Tax rounding" both show the offer "Resume with less context"
    When the user chooses "Keep full history" in "Cart totals"
    Then the offer is gone from "Cart totals" and still shown in "Tax rounding"
    When "Cart totals" runs another turn and again sits unused for 70 minutes
    Then the offer is shown in "Cart totals" again

  @backlog @desktop @priority-low
  Scenario: Telling Claude never to ask about compacting also ends HAL-C2's offer
    Given Claude asked whether to compact before resuming and the user answered never to be asked again
    When the user later comes back to a long Claude conversation on that Claude instance
    Then the offer "Resume with less context" is not shown

  @backlog @mc @desktop @mobile @tui @plugin-claude @priority-low
  Scenario Outline: The offer to continue with less context follows Claude's prompt cache lifetime
    Given a Claude thread with 100,000 tokens in its context window
    And Claude's last reply <cache>
    When the thread has been idle for <ago>
    Then the offer "Resume with less context" is <shown>

    Examples:
      | cache                                 | ago        | shown     |
      | wrote its prompt cache for 5 minutes  | 6 minutes  | shown     |
      | wrote its prompt cache for 1 hour     | 59 minutes | not shown |
      | wrote its prompt cache for 1 hour     | 61 minutes | shown     |
      | wrote no prompt cache                 | 69 minutes | not shown |
      | wrote no prompt cache                 | 70 minutes | shown     |

  @backlog @desktop @mobile @tui @priority-low
  Scenario: The offer reads the thread's newest usage after a provider handoff
    Given a thread moved from Codex to Claude
    When the user reloads the thread
    Then the offer to continue with less context counts the tokens of Claude's latest turn, not an older one

  @desktop @priority-high
  Scenario Outline: The thread says when its provider cannot run
    Given the thread in "shop" runs on Codex
    And Codex <problem>
    When the user looks at the thread
    Then the thread shows "<title>" with "<message>"

    Examples:
      | problem                                                  | title                    | message                                                   |
      | is not installed and HAL-C2 can install it              | Codex provider status    | Open provider setup to install Codex on this environment. |
      | is signed out and HAL-C2 can sign it in                 | Codex is unauthenticated | Open provider setup to sign in.                           |
      | is signed out and can only be signed in from its own CLI | Codex is unauthenticated | Sign in via the CLI to authenticate again.                |
      | is unavailable                                           | Codex provider status    | Codex provider is unavailable.                            |

  @desktop
  Scenario: A provider version known to break turns is flagged even when it is ready
    Given the thread in "shop" runs on Codex 0.9.0
    And Codex 0.9.0 is known to be broken
    When the user looks at the thread
    Then the thread warns "Codex 0.9.0 is known to be broken"

  @desktop
  Scenario: The user installs or signs in to the provider from the thread
    Given the thread shows that Codex is signed out
    When the user opens provider setup from the thread
    Then the setup for Codex opens

  # Upstream #24861: the thread's provider notice had no way to check again, so the user had to
  # leave the thread for Settings > Providers.
  @desktop @backlog @priority-low
  Scenario: The user checks the thread's provider again from its notice
    Given the thread shows that Codex is unavailable
    When the user chooses "Refresh" on the notice
    Then the thread's environment checks Codex and its models again
    And "Refresh" cannot be chosen again until that check ends
    And a failed check is reported the way a refresh from Settings is

  @desktop
  Scenario: A dismissed provider notice stays away until the problem changes
    Given the thread shows that Codex is signed out
    When the user dismisses the notice
    Then the notice is gone
    When Codex later becomes unavailable for another reason
    Then the thread shows the new problem

  @desktop
  Scenario: Antigravity after a restart is not reported as signed out
    Given the thread in "shop" runs on Antigravity
    And Antigravity has not checked its saved sign-in since the environment restarted
    When the user looks at the thread
    Then no provider notice is shown

  @backlog @desktop @priority-low
  Scenario Outline: A message to Antigravity is held with the reason it cannot be sent
    Given the thread in "shop" runs on Antigravity
    And <state>
    When the user writes a message
    Then the message cannot be sent and the user is told "<reason>"

    Examples:
      | state                                                             | reason                                                              |
      | Antigravity is not installed                                      | Install Antigravity in provider settings before sending.            |
      | Antigravity is signed out                                         | Sign in to Antigravity in provider settings before sending.         |
      | no Antigravity model is chosen                                    | Choose an Antigravity model before sending.                         |
      | Antigravity is signed in and lists no models                      | Refresh Antigravity models in provider settings before sending.     |
      | Antigravity is ready and the thread's model has left its catalog  | That Antigravity model is no longer available. Choose another model. |

  @backlog @desktop @priority-low
  Scenario Outline: A message to Antigravity is not held when only starting the turn can tell
    Given the thread in "shop" runs on Antigravity with a model chosen
    And <state>
    When the user writes a message
    Then the message can be sent

    Examples:
      | state                                                                              |
      | Antigravity has not checked its saved sign-in since the environment restarted      |
      | Antigravity reports an error and the thread's model is missing from its catalog    |
      | the thread uses Antigravity's default model and the catalog does not list it       |

  @desktop
  Scenario: Several notices above the composer show one at a time, the most pressing first
    Given the thread shows the error "Rate limited" and the answer to "/usage-limits"
    Then the error is the notice shown and the composer says there are other notices behind it
    When the user asks for the other notices
    Then the answer to "/usage-limits" is shown as well
    When the user presses Escape
    Then only the error is shown again

  @desktop
  Scenario: Dismissing the notice in front brings the next one forward
    Given the thread shows the error "Rate limited" and the answer to "/usage-limits"
    When the user dismisses the error
    Then the answer to "/usage-limits" is the notice shown
    And the composer no longer says there are other notices

  # Upstream #25238: switching threads while a dismissed notice was still going away brought it back.
  @desktop
  Scenario: A notice dismissed just before switching threads stays dismissed
    Given the thread shows the error "Rate limited"
    When the user dismisses the error and at once opens another thread
    And the user comes back to the thread
    Then the error is not shown

  # Upstream #18919: activity notices took the front over a usage limit and hid its recovery
  # actions; errors, warnings and urgent notices now come first, activity behind them.
  @desktop
  Scenario Outline: Errors and warnings stay in front of what the agent is doing
    Given the thread <activity>
    And the thread shows <notice>
    Then <notice> is the notice shown
    And the notice about what the agent is doing waits behind it

    Examples:
      | activity                                                | notice                                  |
      | says it is waiting on the background work "watch tests" | the error "Rate limited"                |
      | says it is waiting on the background work "watch tests" | a usage limit with its recovery actions |

  # Split from the outline above: HAL-C2 has no goal activity notice yet (the
  # goal's banner is the "pursuing a goal" row of the end-of-timeline rule
  # below), so there is no goal notice to put behind the limit.
  # Upstream #18919: activity notices took the front over a usage limit and hid its recovery
  # actions; errors, warnings and urgent notices now come first, activity behind them.
  @backlog @desktop
  Scenario: A usage limit stays in front of a thread working toward a goal
    Given the thread is working toward a goal
    And the thread shows a usage limit with its recovery actions
    Then a usage limit with its recovery actions is the notice shown
    And the notice about what the agent is doing waits behind it

  # Upstream #20299: a time that rounds up to a minute reads as a minute.
  @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: A time just under a minute reads as one minute
    Given a turn has been working for 59.5 seconds
    Then its elapsed time reads "1m", not "60s"

  # Upstream #21499: a turn blocked only in a thread wait looked busy (its label is upstream #21500).
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A turn that only waits on another thread says so
    Given a thread's agent waits for the thread "Add search" to finish
    And nothing else in the turn is running
    Then the thread shows it is waiting on another thread, not working

  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A turn that waits on another thread and runs a command reads as working
    Given a thread's agent waits for the thread "Add search" to finish
    And the agent also runs a command
    Then the thread shows it is working

  # Upstream #22638: automation prompts are long runbooks repeated on every run; they fold to one line.
  @shared @backlog-desktop @backlog-mobile
  Scenario Outline: A message an automation sent is folded to one line
    Given <task> sent its prompt into the thread
    When the user looks at the thread
    Then the message is a one-line bubble reading "Automation" and <label>

    Examples:
      | task                                                         | label                       |
      | the scheduled task "PR dispatcher"                           | "PR dispatcher"             |
      | a scheduled task since deleted, with "Triage new issues" first | "Triage new issues"       |

  # Upstream #22638: opening the fold shows the whole prompt and only then its actions.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Opening an automation message shows its prompt and actions
    Given the scheduled task "PR dispatcher" sent its prompt into the thread
    When the user opens the folded message
    Then the whole prompt is shown
    And the user can open the automation, see when it ran, edit from here and copy the prompt
    And opening it again folds it back to one line

  # Upstream #22638: find reaches into folded automation messages.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Finding text inside a folded automation message opens it
    Given a folded automation message whose prompt mentions "label events"
    When the user finds "label events" in the thread
    Then the message opens with the match shown

  # Upstream #23135: a few messages from other agents pushed the user's own last message off the
  # screen; they fold like automation prompts.
  @shared @backlog-desktop @backlog-mobile
  Scenario Outline: A message another agent sent is folded to one line
    Given <sender> sent "Review notes:" and more lines into the thread
    When the user looks at the thread
    Then the message is a one-line bubble reading <label> and "Review notes:"

    Examples:
      | sender                                      | label                  |
      | the agent of the thread "Review the 2.4 notes" | "Review the 2.4 notes" |
      | an agent whose thread is not known          | "Agent"                |

  # Upstream #23135: another agent's folded message opens whole and leads to its thread.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Opening another agent's message shows it whole and leads to its thread
    Given the agent of "Review the 2.4 notes" sent a message into the thread
    When the user opens the folded message
    Then the whole message is shown with its time, a copy action and "Open thread"
    And "Open thread" opens "Review the 2.4 notes"

  # Upstream #23135: finding text inside a folded agent message opens it.
  @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: Finding text inside a folded agent message opens it
    Given a folded message from another agent mentions "release blocker"
    When the user finds "release blocker" in the thread
    Then the message opens with the match shown

  # Upstream #23135: messages HAL-C2 itself sends stay whole.
  @backlog @shared @priority-low
  Scenario: Messages HAL-C2 sends stay whole
    Given a delegated task's result was sent into the thread by HAL-C2
    Then the message is shown whole, not folded

  # Upstream #22638: older messages carried the schedule as a text prefix.
  @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: An older automation message is shown without its trigger prefix
    Given a message from before automations were marked starts "[Triggered by schedule task: PR dispatcher]"
    When the user opens it
    Then the prompt is shown without that prefix

  # Upstream #34501: steering while the agent wrote its final reply folded that reply away with
  # the run's other superseded work.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A final reply cut short by a steer stays visible
    Given the agent is writing its final reply
    When the user steers the run
    Then the reply written so far stays shown
    But the agent's earlier commentary folds into the run's work

  # Upstream #34649: an interrupted run with a long reason split the reason into a separate indented column.
  @backlog @desktop @priority-low
  Scenario: An interrupted run's footer wraps as one sentence
    Given a run was interrupted with a long reason
    When the user views the timeline at a narrow width
    Then the interruption footer wraps smoothly as a single sentence rather than breaking into separate columns


  # Upstream #25401: thread state stacked as cards over the composer, showing one and hiding the
  # rest. The end of the timeline now reads past, now, next; the composer keeps what affects sending.

  # Upstream #28810: Resume thread was still offered when a run ended with an unresolved approval or runtime request, and clicking it always failed.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Resume thread is hidden while a runtime request is still pending
    Given a thread's latest run ended while an approval or user-input request is still pending
    Then the "Resume thread" action is hidden until the pending request is resolved

  # Upstream #39229: Resume was offered, and always failed, on providers that need a new message to go on.
  @backlog @mc @shared
  Scenario Outline: Resume thread is offered only where it can work
    Given the user stopped a <provider> turn and <what waits>
    Then "Resume thread" is <offered>

    Examples:
      | provider    | what waits                           | offered     |
      | Codex       | nothing waits to be sent             | offered     |
      | Claude      | nothing waits to be sent             | offered     |
      | Antigravity | nothing waits to be sent             | not offered |
      | Pi          | nothing waits to be sent             | not offered |
      | Antigravity | the agent never received the message | offered     |
      | Antigravity | a queued message is held             | offered     |

  Rule: The end of the timeline says what is happening now and what comes next

    @backlog @desktop
    Scenario Outline: What a thread is doing shows at the end of its timeline
      Given <state>
      When the user looks at the thread
      Then the end of the timeline shows it, with <actions>
      And nothing stacks over the composer

      Examples:
        | state                                         | actions                              |
        | a subagent needs the user's input             | Open approval or Open question       |
        | a finished turn left "vp run dev" running     | Stop                                 |
        | the thread is pursuing a goal                 | the goal's usage and its actions     |
        | the thread's messages are still loading       | no actions                           |

    # Upstream #39283: the phone showed a thread's goal but clearing or resuming it meant typing the command.
    @backlog @mobile
    Scenario Outline: A goal is cleared or resumed from the phone without typing
      Given an idle <provider> thread whose goal is <state>
      And the composer holds the unsent draft "Also check tax"
      When the user looks at the goal on the phone
      Then the phone offers to <offered>
      And using it leaves the draft "Also check tax" as it was

      Examples:
        | provider | state    | offered               |
        | Codex    | paused   | clear it or resume it |
        | Codex    | complete | clear it              |
        | Claude   | active   | clear it              |

    # Upstream #39283: Antigravity refuses goal controls, so none are offered.
    @backlog @mobile @priority-low
    Scenario: The phone offers no goal controls a provider would refuse
      Given an Antigravity thread is working toward a goal
      When the user looks at the goal on the phone
      Then the goal is shown with nothing to clear or resume it

    @backlog @desktop
    Scenario: Queued messages show as Up next after the thread's status
      Given two messages are queued behind the running turn
      When the user looks at the thread
      Then the end of the timeline shows them under "Up next", after the thread's status
      And each can be edited, sent now or steered, removed or moved

    @backlog @desktop @priority-low
    Scenario: The agent's task list is in the work log where it wrote it
      Given the agent wrote a task list and has done 2 of its 5 steps
      When the user looks at the work log
      Then the update reads "Tasks 2/5" with the current step, and opens to every step

    @backlog @desktop
    Scenario Outline: What affects sending stays with the composer
      Given <state>
      Then the composer says so

      Examples:
        | state                                    |
        | the environment is offline or reconnecting |
        | the branch changed under the thread      |
        | a usage limit was reached                |

    @backlog @desktop @priority-low
    Scenario: Scroll to end names what waits at the end
      Given the end of the timeline is out of view
      And the thread needs the user's input and has 2 queued messages
      Then "Scroll to end" reads "Needs input · 2 queued"

    # Upstream #23590: reloading or opening a thread while its provider session was still starting
    # hid the timeline's Working indicator until the first streaming event arrived.
    @backlog @desktop
    Scenario: Opening a thread while its provider session is starting shows the Working state
      Given a thread's provider session is currently in the "starting" phase
      When the user opens or reloads that thread
      Then the timeline immediately displays the Working indicator until the session finishes starting or completes
