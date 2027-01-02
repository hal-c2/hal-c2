# Sources:
#   https://github.com/pingdotgg/t3code/pull/37508
#   https://github.com/pingdotgg/t3code/pull/37725
#   https://github.com/pingdotgg/t3code/pull/37076
#   https://github.com/pingdotgg/t3code/pull/38031
#   https://github.com/pingdotgg/t3code/pull/37767
#   https://github.com/pingdotgg/t3code/pull/37267
#   https://github.com/pingdotgg/t3code/pull/35683
#   https://github.com/pingdotgg/t3code/pull/32330
#   https://github.com/pingdotgg/t3code/pull/21527
#   https://github.com/pingdotgg/t3code/pull/26540
#   https://github.com/pingdotgg/t3code/pull/26565
#   https://github.com/pingdotgg/t3code/pull/23467
#   https://github.com/pingdotgg/t3code/pull/22128
#   https://github.com/pingdotgg/t3code/pull/15870
#   https://github.com/pingdotgg/t3code/pull/16329
#   https://github.com/pingdotgg/t3code/pull/16330
#   https://github.com/pingdotgg/t3code/pull/18824
#   https://github.com/pingdotgg/t3code/pull/18698
#   https://github.com/pingdotgg/t3code/pull/18351
#   https://github.com/pingdotgg/t3code/pull/18476
#   https://github.com/pingdotgg/t3code/pull/25477
#   https://github.com/pingdotgg/t3code/pull/25627
#   https://github.com/pingdotgg/t3code/pull/21395
#   https://github.com/pingdotgg/t3code/pull/25824
#   https://github.com/pingdotgg/t3code/pull/25632
#   https://github.com/pingdotgg/t3code/pull/26643
#   https://github.com/pingdotgg/t3code/pull/28625
#   apps/mobile/src/connection/app-state-wakeups.ts (probe vs reconnect after 10 seconds)
#   apps/mobile/src/connection/background-activity.ts
#   apps/mobile/src/connection/background-activity-scopes.ts
#   apps/mobile/src/features/connection/EnvironmentConnectionNotice.tsx (cached data notices)
#   apps/mobile/src/features/threads/floating-working-status.ts (tap to reconnect)
#   apps/mobile/src/features/threads/ThreadRouteScreen.tsx (thread unavailable, reconnect or manage environments, restore draft failure)
#   apps/mobile/src/features/threads/ThreadDetailScreen.tsx (conversation could not be displayed)
#   apps/mobile/src/components/RenderErrorBoundary.tsx, apps/mobile/src/Stack.tsx (screen failed to draw, exits, pane failures)
#   apps/mobile/src/features/threads/ThreadCreationFailedCard.tsx (task that could not be started)
#   apps/mobile/src/features/threads/floating-working-control.tsx (agents and queue shortcuts, compacting)
#   apps/mobile/src/features/threads/threadContentPresentation.ts (loading, not cached, deleted)
#   apps/mobile/src/features/settings/SettingsClientStorageRouteScreen.tsx
#   apps/mobile/src/state/client-cache-state.ts
#   apps/mobile/src/persistence/mobile-database.ts
#   apps/mobile/src/connection/catalog-store.ts (the record of paired environments, earlier-format migration)
#   apps/mobile/src/Stack.tsx (outbox drain worker)
#   apps/mobile/src/state/thread-outbox.ts, thread-outbox-model.ts, thread-outbox-storage.ts (waiting messages kept on disk)
#   apps/mobile/src/state/use-thread-outbox-drain.ts (delivery order, retry delay, refused and oversized messages)
#   apps/mobile/src/state/pending-thread-creation.ts, recover-failed-thread-draft.ts (refused new tasks)
#   apps/mobile/src/state/edit-pending-thread-message.ts (pull a waiting message back)
#   apps/mobile/src/state/use-composer-drafts.ts, apps/mobile/src/features/cloud/cloud-drafts.ts (unsent work across sign-out)
# MC reconnection and replay are specified in features/connections/. This file covers
# what a phone does as the system suspends and resumes it, and what it keeps offline.
#   https://github.com/pingdotgg/t3code/pull/35072

Feature: Staying useful through backgrounding and bad connections
  Phones suspend apps and lose the network often. The app keeps what it last saw, says
  plainly when it is stale, and catches up quickly when it can.

  Background:
    Given the phone is paired with "My MacBook"
    And the user has opened the thread "Fix checkout" before

  # Upstream #26540: on iOS a trip to the home screen of a second or two suspended the app and cost a
  # reconnect; the app now asks the system for a short grace period so the connection survives.
  @mobile
  Scenario: Returning to the app after a moment checks the connection quickly
    Given the user switched away from the app for 5 seconds
    When the user returns to the app
    Then the phone checks the existing connection instead of reconnecting

  # Passes today; upstream #25824 keeps a connection that still answers, see the backlog scenario below.
  @mobile @priority-high
  Scenario: Returning to the app after a longer break reconnects
    Given the user switched away from the app for a minute
    When the user returns to the app
    Then the phone reconnects to "My MacBook"
    And "Fix checkout" catches up on what happened while the app was away

  # Upstream #28625: Android 15 and later block a backgrounded app's network and lift the block just
  # after it returns; a phone that looked before the lift stayed on "You are offline".
  @backlog @mobile @priority-high
  Scenario: The phone reconnects once Android lifts its network block
    Given the user returns to the app on Android before the system lifts its network block
    Then the phone shows that it is offline
    When the system lifts the block
    Then the phone reconnects to "My MacBook" without the user leaving the app

  # Upstream #25824: a return after 10 seconds or more always threw the connection away, so every
  # return showed "Reconnecting" and reloaded the thread list. The phone now checks it first.
  @backlog @mobile @priority-high
  Scenario: Returning to the app after a longer break keeps a connection that still answers
    Given the user switched away from the app for a minute
    And the connection to "My MacBook" still answers
    When the user returns to the app
    Then the phone keeps the connection without showing "Reconnecting"
    And "Fix checkout" catches up on what happened while the app was away

  # Upstream #25824: the phone tells a dead connection from a slow one by asking "My MacBook" over a
  # fresh request; one lost packet on a phone network does not cost a live connection.
  @backlog @mobile @priority-high
  Scenario Outline: A connection that died while the app was away is replaced quickly
    Given the phone reaches "My MacBook" over <route>
    And the connection died while the app was away
    When the user returns to the app
    And "My MacBook" answers a fresh request
    Then the phone reconnects <when>

    Examples:
      | route         | when                                     |
      | the local LAN | at once                                  |
      | Tailscale     | once the old connection was silent 2.5 s |

  # Upstream #25824: a live connection over Tailscale relays or a VPN that took over 3 seconds to
  # answer was torn down.
  @backlog @mobile
  Scenario Outline: A connection is given time to answer that suits its route
    Given the phone reaches "My MacBook" over <route>
    And the user switched away from the app for 5 seconds
    And "My MacBook" cannot be reached by a fresh request either
    When the user returns to the app
    Then the phone waits <wait> for the connection to answer before replacing it

    Examples:
      | route         | wait       |
      | the local LAN | 3 seconds  |
      | Tailscale     | 15 seconds |

  # Upstream #16329: the Git status read before the break stayed on screen.
  # Upstream #16330: same change as #16329.
  @backlog @mobile
  Scenario: The Git status of the open thread is refreshed after a reconnect
    Given "Fix checkout" showed its checkout as clean
    And a file was added to its checkout while the app was away for a minute
    When the user returns to the app and the phone reconnects to "My MacBook"
    Then the thread header's Git menu and the Git sheet read "1 changed"
    And the status is asked for once for each place that shows it

  # Upstream #25627: the app reopened on "Thread unavailable" before it had read its cache.
  @mobile @priority-high
  Scenario: Cached threads open without a connection
    Given "My MacBook" is unreachable
    When the user opens "Fix checkout"
    Then the last known conversation is shown
    And the user is told cached data remains available until the connection returns

  # Upstream #25627: a thread that cannot load is not a dead end; it gives way to a new task.
  # Dropped: upstream #26565 found that the draft loses the thread when it can still load, and stopped
  # it for an environment that reconnects. HAL-C2 opens no draft for any of these; each says what is
  # wrong and offers the way on instead:
  #   unreachable: "A thread opened while its environment reconnects opens once it syncs" (the phone
  #     keeps retrying an environment it cannot reach)
  #   failed to connect: "A thread opened while its environment refuses the phone says why"
  #   removed: "A thread of an environment the phone no longer has offers the environment settings"
  #   deleted: "A thread deleted elsewhere is reported when it is open" and "A thread missing from a
  #     connected environment offers to reconnect it"
  @dropped @mobile
  Scenario Outline: A thread that cannot be shown gives way to a new task
    Given <why>
    When the user opens a thread the phone has never loaded
    Then a new task's draft opens on "My MacBook" in its place

    Examples:
      | why                                                            |
      | "My MacBook" is unreachable                                     |
      | "My MacBook" failed to connect                                  |
      | "My MacBook" was removed                                        |
      | the thread was deleted                                         |

  # Upstream #26565: a thread opened while its environment reconnects waited as a draft and was lost;
  # it now waits on "Thread unavailable" with Reconnect and opens by itself once it syncs.
  @mobile @priority-high
  Scenario: A thread opened while its environment reconnects opens once it syncs
    Given "My MacBook" is reconnecting after a failed connection
    When the user opens a thread the phone has never loaded, from a notification or a link
    Then the user is told the thread is unavailable for now and offered to reconnect
    And no new task's draft takes its place
    And once "My MacBook" has synced the thread, it opens by itself

  # Upstream #25627's failed connection, with nothing of the thread cached. Retrying does not mend a
  # refusal, so the phone must not promise that the thread opens by itself.
  @backlog @mobile
  Scenario: A thread opened while its environment refuses the phone says why
    Given "My MacBook" no longer accepts the phone's pairing
    When the user opens a thread the phone has never loaded
    Then the user is told the thread is unavailable and why "My MacBook" refused the phone
    And the user is offered to pair with "My MacBook" again
    And no new task's draft takes its place

  # Upstream #25627: an environment reads as connecting until its connection first reports.
  @backlog @shared
  Scenario: An environment reads as connecting until its connection reports
    Given the app has just opened and "My MacBook" has not answered yet
    When the user looks at "My MacBook" or opens one of its cached threads
    Then "My MacBook" reads as connecting, not as available or unavailable
    And the cached thread opens from the client's cache without waiting for the connection

  # Upstream #18351. Changing a pull request (reviewing, merging, commenting) still needs
  # the connection; only reading and drafting work offline.
  @backlog @mobile @priority-low
  Scenario: Pull requests opened before stay readable offline
    Given the user opened pull request 42 with its activity, review guide and diffs
    And "My MacBook" is unreachable
    When the user opens the pull requests page and pull request 42
    Then the last known list, details, activity, review guide and diffs are shown
    And the user can still start working on pull request 42 or draft with the agent

  @backlog @mobile
  Scenario: Work on a pull request asked for offline is sent once the connection returns
    Given "My MacBook" is unreachable
    When the user starts working on pull request 42
    Then the new task waits to be sent
    When "My MacBook" becomes reachable
    Then the new task is sent

  @backlog @mobile @priority-low
  Scenario: A pull request whose environment is offline loads from another that has its repository
    Given "My MacBook" is unreachable
    And the connected "Office PC" has a checkout of the same repository
    When the user opens pull request 42 from "My MacBook"
    Then pull request 42 is read through "Office PC"
    And its files, reviewers and review open through "Office PC" too

  @backlog @mobile @priority-low
  Scenario: A pull request two environments list shows the connected one's copy
    Given "My MacBook" is unreachable and the connected "Office PC" lists the same pull request 42
    When the user opens the pull requests page
    Then pull request 42 is listed once, from "Office PC"

  @backlog @mobile @priority-low
  Scenario Outline: The phone keeps a bounded copy of pull requests per environment
    Given the phone has cached pull requests from "My MacBook"
    When <limit> is passed
    Then the oldest cached pull request answers are dropped first

    Examples:
      | limit                                     |
      | 30 days since an answer was saved         |
      | 256 saved answers                         |
      | 32 MiB of saved answers                   |

  @backlog @mobile @priority-low
  Scenario: A pull request answer larger than 4 MiB is not kept offline
    Given pull request 42's diff is larger than 4 MiB
    When the user reads it and goes offline
    Then the diff of pull request 42 will load when the connection returns

  # Upstream #18476. A saved project stays chosen while its environment is offline.
  @backlog @mobile @priority-low
  Scenario: Thread and pull request list filters are restored on the next launch
    Given the user filtered the threads to the project "shop" on "My MacBook"
    And the user filtered the pull requests of "My MacBook" to open ones awaiting the user's review
    When the user closes the app and opens it again while "My MacBook" is unreachable
    Then the threads are still filtered to "shop"
    And the pull requests of "My MacBook" are still filtered the same way

  @mobile @priority-high
  Scenario: The app keeps retrying on its own
    Given "My MacBook" is unreachable
    Then the user is told the app will keep retrying automatically
    When "My MacBook" becomes reachable
    Then the thread list is current again without the user doing anything

  @mobile
  Scenario: A working agent's status offers to reconnect when the connection drops
    Given an agent is working in "Fix checkout"
    When the connection to "My MacBook" is lost
    Then the working status shows the connection is lost
    When the user taps the working status
    Then the phone reconnects to "My MacBook"

  @mobile
  Scenario Outline: The thread's status says how the connection stands
    Given <situation>
    When the user is in "Fix checkout"
    Then the status reads "<label>"

    Examples:
      | situation                                        | label                                      |
      | the phone is connecting to "My MacBook"          | Reconnecting to My MacBook...              |
      | the phone retries after a failed attempt         | Failed to connect. Retrying My MacBook...  |
      | the phone has no network                         | You are offline                            |
      | "My MacBook" runs a version this app cannot use  | Client not supported                       |
      | "My MacBook" refused the connection              | Failed to connect to My MacBook            |

  # Upstream #26643: a reconnect that had failed once, even in the background, opened on "Failed to connect".
  @mobile
  Scenario: A thread opened while reconnecting waits before calling it a failure
    Given the phone's last attempt to reach "My MacBook" failed and it is reconnecting
    When the user opens "Fix checkout"
    Then the status reads "Reconnecting to My MacBook..."
    And it reads "Failed to connect. Retrying My MacBook..." only if the reconnect still fails 5 seconds later

  @mobile
  Scenario Outline: The thread's status says what the phone is doing while the conversation loads
    Given the phone is connected to "My MacBook"
    And <situation>
    When the user opens "Fix checkout"
    Then the status reads "<label>"

    Examples:
      | situation                                              | label                |
      | the phone has no messages of "Fix checkout" yet        | Loading messages...  |
      | the phone shows cached messages while it catches up    | Syncing messages...  |

  # Upstream #37076: a syncing label came and went above the composer on every thread opened, and
  # moved the composer each time. Moves the passing "Syncing messages..." status above to the thread's header.
  @backlog @mobile
  Scenario Outline: Opening a thread that catches up <how> does not move the composer
    Given the phone shows cached messages of "Fix checkout"
    When the user opens "Fix checkout" and it catches up <how>
    Then the composer stays where it is
    And <label>

    Examples:
      | how     | label                                                                     |
      | slowly  | the thread's header says it is syncing, then names the thread's place again |
      | at once | nothing says it is syncing                                                |

  @mobile
  Scenario: The thread's status says when the agent is compacting the conversation
    Given the agent is compacting the conversation of "Fix checkout"
    When the user is in "Fix checkout"
    Then the status reads "Compacting…"

  @backlog @mobile
  Scenario: A new task's status says it is being prepared before the thread exists
    Given the user started a new task in a new worktree and "My MacBook" has not created the thread yet
    Then the status reads "Setting up worktree…"
    When the task is not using a new worktree
    Then the status reads "Starting…"

  # Upstream #37267: a thread the phone had just created flashed that it was syncing messages.
  @backlog @mobile @priority-low
  Scenario: A thread the phone is creating does not say it is syncing messages
    When the user sends the first message of a new task
    Then the thread's status never reads "Syncing messages..." while the environment creates the thread

  # Upstream #25477: a new thread read before its creation landed was marked unavailable.
  @backlog @mobile
  Scenario: A new task's thread is not read before the environment has created it
    Given the user started a new task over a slow connection
    And "My MacBook" has not created the thread yet
    When "My MacBook" creates the thread and the agent starts
    Then the thread shows the agent working instead of "Starting…"
    And going back and opening the thread again shows it, not "Thread unavailable"

  # Upstream #25632: a tap on the new thread's row read it before its creation landed, and the
  # thread stayed on "Starting…" and then read "Thread unavailable".
  @backlog @mobile
  Scenario: Opening a new task's row before the environment has created it shows the run
    Given the user started a new task and "My MacBook" has not created the thread yet
    When the user opens the new thread's row in the thread list
    And "My MacBook" creates the thread and the agent starts
    Then the thread shows the agent working
    And opening the thread again shows it, not "Thread unavailable"

  @backlog @mobile
  Scenario: The thread's status gives way to a pending question or approval
    Given an agent is working in "Fix checkout"
    When the agent asks the user to approve a command
    Then the working status is not shown while the approval waits

  # Upstream #37508: the conversation slid up and down at each turn's start and end and at each short reconnect.
  @backlog @mobile
  Scenario Outline: The conversation on the phone stays where it is when <change>
    Given the user is reading the end of "Fix checkout" on the phone
    When <change>
    Then the messages already shown do not move
    And <status>

    Examples:
      | change                                  | status                                                                     |
      | a turn starts                           | how long it has been working is shown below the message that started it    |
      | the turn ends                           | the same line says how long it worked                                      |
      | the connection drops and retries itself | the thread's header says it is reconnecting                                |
      | the conversation is being compacted     | the conversation says so once, where the notice of the compaction will be  |

  # Upstream #37508: a connection that needs the user keeps its notice above the composer.
  @backlog @mobile
  Scenario: A connection the user has to mend is shown where it can be tapped
    Given the phone is offline or "My MacBook" refuses the connection
    When the user is in "Fix checkout"
    Then a notice beside the composer says so
    And tapping the notice tries to connect again

  @backlog @mobile
  Scenario: The thread's status leads to the subagents and the queue
    Given an agent is working in "Fix checkout" with two subagents and three queued messages
    Then the status offers to open the agents and says "3 queued"
    When the user chooses the queued messages
    Then the queue opens for reordering, steering or removal

  # Upstream #21395: background work that outlives the turn is reachable from the status, and
  # Stop ends it without touching the draft.
  @mobile @priority-high
  Scenario: Background work left after the turn can be seen and stopped
    Given the turn in "Fix checkout" ended with a subagent still running
    Then the thread's status says one piece of background work is running and offers Stop
    When the user opens the background work
    Then the running subagent is listed and leads to its thread
    When the user chooses Stop
    Then the subagent is stopped
    And the draft in "Fix checkout" is kept

  # Upstream #37767: background work is a line at the end of the conversation, where a row above the composer used to push the feed up and down.
  @mobile @backlog @priority-low
  Scenario: Background work starting or ending does not move the conversation
    Given the user is reading the end of "Fix checkout" on the phone
    When the agent leaves the command "sleep 120" running in the background
    Then the conversation ends with a line naming the command and offering Stop, above the composer
    And what the user was reading stays where it was
    When the command ends
    Then the line goes away and what the user was reading stays where it was

  # Upstream #21395: a stop the user may not make, or that fails, says so and can be retried.
  @mobile
  Scenario: A stop that fails can be tried again
    Given "Fix checkout" has a subagent running after its turn
    And the environment refuses the stop
    When the user chooses Stop
    Then the user is told the work could not be stopped
    And Stop is offered again

  # Upstream #21395: the open thread's status shows its snooze, settle and woke state with the
  # action that undoes it.
  @mobile
  Scenario Outline: An open thread's status offers the way back from its state
    Given "Fix checkout" <state>
    When the user opens "Fix checkout"
    Then the thread's status says "<status>" and offers "<action>"
    When the user chooses "<action>"
    Then "Fix checkout" <after>

    Examples:
      | state                     | status           | action    | after                     |
      | is settled                | Settled          | Un-settle | is active again           |
      | is snoozed until tomorrow | Snoozed          | Wake now  | is active again           |
      | woke from a snooze        | Woke from snooze | Dismiss   | is no longer marked woke  |

  @mobile
  Scenario: A conversation that cannot be loaded says why
    Given "My MacBook" is connected and refuses to send "Fix checkout"
    When the user opens "Fix checkout"
    Then the user is told the conversation could not be loaded and the reason given

  @backlog @mobile
  Scenario: A conversation the phone cannot draw says so and leaves the rest of the thread usable
    Given "Fix checkout" holds a message the phone fails to draw
    When the user opens "Fix checkout"
    Then the user is told the conversation couldn't be displayed
    And the composer and the thread's header are still usable

  @backlog @mobile
  Scenario: A thread missing from a connected environment offers to reconnect it
    Given "My MacBook" is saved but "Fix checkout" is not in the snapshot the phone has of it
    And the phone has finished loading
    When the user opens a link to "Fix checkout"
    Then the user is told the thread is not available in the current snapshot
    And the user is offered to reconnect "My MacBook"

  @backlog @mobile
  Scenario: A thread of an environment the phone no longer has offers the environment settings
    Given the phone has no saved environment that holds "Fix checkout"
    When the user opens a link to "Fix checkout"
    Then the user is told the thread is not available in the current snapshot
    And the user is offered to manage environments

  @mobile
  Scenario: A thread link is not called unavailable while the phone is still loading
    Given the phone is still loading its environments
    When the user opens a link to "Fix checkout"
    Then the user sees that the thread is opening
    And the thread is not reported unavailable

  @mobile
  Scenario: A thread deleted elsewhere is reported when it is open
    Given "Fix checkout" is open on the phone
    When "Fix checkout" is deleted on another device
    Then the user is told the thread was deleted or is no longer available

  @mobile @priority-high @backlog-mobile
  Scenario: Messages written offline are sent in order once the connection returns
    Given "My MacBook" is unreachable
    When the user sends "first" and then "second" in "Fix checkout"
    And "My MacBook" becomes reachable
    Then "first" is sent before "second"

  # Upstream #37725: one thread's slow send held back the waiting messages of every other thread.
  @backlog @mobile
  Scenario: A slow message in one thread does not hold back the others
    Given messages are waiting to send in "Fix checkout" and "Update README"
    And the message in "Fix checkout" has a large video that is still uploading
    When "My MacBook" becomes reachable
    Then the message in "Update README" is sent without waiting for the video
    And later messages in "Fix checkout" still wait for the one with the video

  # Upstream #23467: messages queued offline stay at the bottom of the thread, marked pending,
  # and the thread stays selected in the sidebar.
  @backlog @mobile @priority-low
  Scenario: A message written offline waits at the bottom of the thread, marked as waiting
    Given "My MacBook" is unreachable
    When the user sends "first" in "Fix checkout"
    Then "first" is shown at the bottom of "Fix checkout" as waiting to send
    And "Fix checkout" stays selected in the sidebar

  @mobile @priority-high @backlog-mobile
  Scenario: A message the environment rejects after reconnecting is kept for the user
    Given the user sent "first" while offline
    And the environment rejects "first" when the connection returns
    Then "first" is no longer waiting to send
    And "first" is back in the draft of its thread, where the user can edit or delete it

  @backlog @mobile @priority-low
  Scenario: The user sees how much each environment stores on the phone
    When the user opens client storage settings
    Then the storage used by "My MacBook" is shown

  @backlog @mobile @priority-low
  Scenario: Clearing one environment's cache keeps the connection
    When the user clears the cache for "My MacBook" and confirms
    Then offline threads for "My MacBook" are removed from the phone
    And the phone stays paired with "My MacBook"

  @backlog @mobile @priority-low
  Scenario: Attached images already on the phone are not downloaded again after a reconnect
    Given the phone has shown a thread with three attached photos
    When the app comes back from the background and reconnects
    Then the photos show from the phone's cache without being downloaded again

  # Upstream #21527: each image had a fresh signed address, so the phone downloaded it again
  # every time a thread reopened.
  @backlog @mobile @priority-low
  Scenario Outline: An image that cannot have changed is not downloaded again
    Given the phone has shown <image>
    When the user reopens the thread after restarting the app
    Then the image shows from the phone's cache

    Examples:
      | image                                          |
      | an image in the chat from a workspace file     |
      | an image uploaded to a GitHub pull request     |
      | an image from a GitHub file pinned to a commit |

  # Upstream #21527: a changed file, or a file on a branch, may hold a new picture.
  @backlog @mobile @priority-low
  Scenario: An image whose file changed is downloaded fresh
    Given the phone has shown the workspace image "docs/mock.png"
    When an agent edits "docs/mock.png" and the user reopens the thread
    Then the new picture is downloaded and shown
    And an image from a GitHub branch is downloaded again as before

  @backlog @mobile @priority-low
  Scenario: Clearing all client caches asks first
    When the user asks to clear all client caches
    Then the user is asked to confirm
    When the user cancels
    Then nothing is cleared

  @backlog @mobile @priority-low
  Scenario: The splash screen waits for the user's appearance settings
    Given the user chose a dark theme
    When the app starts
    Then the first screen the user sees already uses the dark theme

  @mobile @priority-high
  Scenario: Drafts are saved before the system suspends the app
    Given the user has typed "add a test" in "Fix checkout"
    When the system suspends and later terminates the app
    And the user opens the app again
    Then the draft in "Fix checkout" still reads "add a test"

  @mobile @priority-high @backlog-mobile
  Scenario: Messages waiting to send survive the app being closed
    Given "My MacBook" is unreachable
    And the user sent "add a test" in "Fix checkout"
    When the system suspends and later terminates the app
    And the user opens the app again
    Then "add a test" is still waiting to send in "Fix checkout"
    When "My MacBook" becomes reachable
    Then "add a test" is sent

  @mobile @priority-high @backlog-mobile
  Scenario: A dropped connection never discards a message waiting to send
    Given the user sent "add a test" in "Fix checkout"
    And the connection to "My MacBook" drops before it answers
    Then "add a test" stays waiting to send
    And the phone tries again with a delay that grows up to 16 seconds

  @backlog @mobile @priority-high
  Scenario: A new task the environment already created is not created twice
    Given the user started the task "Add search" while "My MacBook" was unreachable
    And "My MacBook" had already created that thread before the phone heard back
    When the phone reconnects
    Then the task is not created a second time
    And the task is no longer listed as pending

  @mobile @backlog-mobile
  Scenario: A message for a thread that no longer exists is dropped
    Given the user sent "add a test" to "Fix checkout" while offline
    And "Fix checkout" was deleted from another device
    When the phone reconnects and has the current thread list
    Then "add a test" is not sent
    And "add a test" is no longer waiting to send

  @mobile @backlog-mobile
  Scenario: A message is not judged missing before the thread list has loaded
    Given the user sent "add a test" to "Fix checkout" while offline
    And "My MacBook" has reconnected but its thread list has not arrived
    Then "add a test" keeps waiting to send

  @mobile @priority-high @backlog-mobile
  Scenario: A refused message joins what the user has typed in the draft since
    Given the user sent "add a test" in "Fix checkout" while offline
    And the user has typed "also check lint" in the draft of "Fix checkout" since
    When the environment refuses "add a test" when the connection returns
    Then the draft of "Fix checkout" holds "add a test" together with "also check lint"
    And the model and mode the message was sent with are restored with it
    And the user is told why it was refused

  @backlog @mobile
  Scenario: A refused message waits for room in the draft before it returns
    Given the draft of "Fix checkout" holds attachments
    And a refused message carries attachments that together exceed the limit for one message
    Then the message is not restored yet
    And the user is told to remove attachments from the draft first
    When the user removes enough attachments
    Then the refused message returns to the draft

  @backlog @mobile @priority-high
  Scenario: A new task the environment refuses reopens in the new task editor
    Given the user started the task "Add search" while offline
    And the environment refuses the task when the connection returns
    Then the thread of the task says it could not be sent and why
    When the user reopens it
    Then the new task editor holds the prompt, attachments, project and workspace choices the user had
    And what the user was typing for that project is left alone

  @backlog @mobile
  Scenario: A refused task that cannot be put back in the editor says why and stays in the thread
    Given the environment refused the task "Add search"
    And the phone cannot restore the draft of the task
    When the user chooses to edit the task
    Then the user is told the draft could not be restored and why
    And the thread of the task still offers to edit it

  @backlog @mobile @priority-high
  Scenario: Work typed into a task that failed to start comes back with it
    Given the user started the task "Add search" and typed more into its thread while it was being set up
    And the environment refuses the task
    When the user reopens the task
    Then the extra text and attachments are in the new task editor
    And the thread's own draft is empty

  # Upstream #38031: an image pasted into the failed task's thread while it was being reopened was lost.
  @backlog @mobile @priority-high
  Scenario: An image still being prepared while a failed task reopens comes along
    Given the environment refused the task "Add search"
    And the user pasted an image into its thread that is still being prepared
    When the user reopens the task and the image is ready a moment later
    Then the image is in the new task editor
    And none is left behind in the thread's own draft

  @backlog @mobile @priority-high
  Scenario: A reopened task with too many attachments keeps every file
    Given a refused task has more attachments than one message can carry
    When the user reopens the task
    Then every attachment is still in the editor
    And the user is asked to remove attachments before sending

  @backlog @mobile @priority-high
  Scenario: A queued file larger than the environment accepts returns to the draft
    Given the user sent a message with a file attached while offline
    And the file is larger than "My MacBook" accepts
    When the phone reconnects
    Then the message is not sent
    And the message and its file are back in the draft
    And the user is told the file is too large

  @backlog @mobile
  Scenario: A queued file is returned when the environment takes no file attachments
    Given the user sent a message with a file attached while offline
    And "My MacBook" does not accept file attachments
    When the phone reconnects
    Then the message is not sent
    And the message and its file are back in the draft
    And the user is told the server does not support file attachments

  @backlog @mobile
  Scenario: Unreadable waiting messages are reported without blocking the others
    Given one waiting message cannot be read from the phone's storage
    When the app loads the waiting messages
    Then the user is told some queued messages could not be loaded
    And the unreadable message and its files are kept on the phone
    And the other waiting messages are still sent
    And the user can dismiss the notice or try loading again

  @backlog @mobile
  Scenario: A waiting message whose model is no longer available goes back to the draft
    Given the user sent "add a test" in "Fix checkout" with an Antigravity model while offline
    And "My MacBook" no longer has that model set up when the connection returns
    Then "add a test" is not sent
    And "add a test" is back in the draft of "Fix checkout"
    And the user is told to set Antigravity up on the desktop or choose another model

  @backlog @mobile
  Scenario: A waiting message keeps trying while the environment's settings have not arrived
    Given the user sent "add a test" in "Fix checkout" while offline
    And "My MacBook" has reconnected but has not yet sent its settings
    Then "add a test" keeps waiting to send
    And the phone tries again with a delay that grows up to 16 seconds
    When the settings arrive
    Then "add a test" is sent

  @backlog @mobile
  Scenario: A waiting message is sent with the permissions and mode it was written with
    Given the user switched "Fix checkout" to plan mode with full access and sent "add a test" while offline
    When "My MacBook" becomes reachable
    Then the thread's mode and permissions are changed first
    And "add a test" is sent after them

  @backlog @mobile
  Scenario: A thread whose mode could not be changed keeps its message waiting
    Given the user sent "add a test" in "Fix checkout" in a different mode than the thread has
    And the environment does not answer the request to change the mode
    Then "add a test" keeps waiting to send
    And "add a test" is not returned to the draft

  @backlog @mobile
  Scenario: A waiting attachment that fails for a reason other than the connection returns the message
    Given the user sent "add a test" with a photo in "Fix checkout" while offline
    And the environment refuses the photo when the connection returns
    Then "add a test" and the photo are back in the draft of "Fix checkout"
    And the user is told the reason the environment gave

  @mobile @backlog-mobile
  Scenario: A thread's stuck message does not hold up another thread
    Given "add a test" in "Fix checkout" cannot be sent yet
    And "update the readme" is waiting in "Docs pass" on the same environment
    When the environment is connected
    Then "update the readme" is sent

  @backlog @mobile
  Scenario: A new task whose project was removed is dropped
    Given the user started the task "Add search" in "shop" while offline
    And "shop" was removed from "My MacBook"
    When the phone reconnects and has the current project list
    Then the task is not sent
    And the task is no longer listed as pending

  @backlog @mobile
  Scenario: A new task is sent from the folder saved with it when its project has not loaded
    Given the user started the task "Add search" in "shop" while offline
    And "My MacBook" has reconnected but its project list has not arrived
    Then the task is sent to the project folder it was started with

  @backlog @mobile
  Scenario: A new task that is not complete waits for the user to finish it
    Given the user wrote the task "Add search" in "shop" in a new worktree but chose no base branch
    When "My MacBook" is reachable
    Then the task is not sent
    And the task stays listed with the pending tasks
    When the user chooses a base branch in the new task editor
    Then the task is sent

  @backlog @mobile
  Scenario: A waiting message is not sent while the user is editing it
    Given the user sent "add a test" in "Fix checkout" while offline
    And the user is editing the waiting message in the composer
    When "My MacBook" becomes reachable
    Then "add a test" is not sent
    And the photos already uploaded for it are kept for the editor

  @backlog @mobile @priority-high
  Scenario: A message waiting to send can be pulled back into the composer
    Given the user sent "add a test" with a photo in "Fix checkout" while offline
    When the user edits the waiting message
    Then "add a test", the photo and the model choice are in the composer of "Fix checkout"
    And "add a test" is no longer waiting to send

  @mobile @backlog-mobile
  Scenario: A message that is being sent cannot be pulled back
    Given the phone is sending "add a test" to "My MacBook"
    When the user tries to edit it
    Then nothing changes
    And "add a test" is delivered once

  @backlog @mobile
  Scenario: Pulling a message back is refused when the composer would hold too many attachments
    Given the composer of "Fix checkout" already holds attachments
    And a waiting message has attachments that together exceed the limit for one message
    When the user edits the waiting message
    Then the user is told to remove attachments from the composer first
    And the message keeps waiting to send

  @backlog @mobile
  Scenario: A pull back that cannot be completed leaves the draft as it was
    Given the user typed "also check lint" in the composer of "Fix checkout"
    And "add a test" is waiting to send
    When the user edits the waiting message and the phone cannot take it out of the queue
    Then the composer still reads "also check lint"
    And "add a test" keeps waiting to send

  # HAL-C2 Connect was removed; remote access is LAN pairing, Tailscale, SSH and clustering.
  @dropped @mobile
  Scenario: Signing out keeps the unsent work of relayed environments
    Given the user has drafts and waiting messages for "Office Mac", reached through HAL-C2 Connect
    When the user signs out of HAL-C2 Connect
    Then the relayed environments are removed from the phone
    And the drafts and waiting messages for them are kept for that account

  # HAL-C2 Connect was removed; remote access is LAN pairing, Tailscale, SSH and clustering.
  @dropped @mobile
  Scenario: Signing back in restores that account's unsent work
    Given the user signed out with drafts and waiting messages for "Office Mac"
    When the user signs in to the same account again
    Then the drafts are back, merged with anything typed since
    And the waiting messages are sent once "Office Mac" connects

  # HAL-C2 Connect was removed; remote access is LAN pairing, Tailscale, SSH and clustering.
  @dropped @mobile
  Scenario: Another account does not receive the previous account's unsent work
    Given the user signed out with drafts and waiting messages for "Office Mac"
    When a different account signs in on the phone
    Then the previous account's drafts and waiting messages are not shown
    And they are kept until that previous account signs in again

  # HAL-C2 Connect was removed; remote access is LAN pairing, Tailscale, SSH and clustering.
  @dropped @mobile
  Scenario: Unsent work that could not be saved at sign-out is not lost
    Given the phone cannot save the waiting messages for relayed environments
    When the user signs out of HAL-C2 Connect
    Then the drafts and waiting messages stay on the phone
    And saving them is tried again the next time the app starts or an account signs in

  @backlog @mobile @priority-low
  Scenario: Client storage with nothing kept says so
    Given the phone has used no environment yet
    When the user opens client storage
    Then the user is told there is no cached data
    And clearing caches is not offered

  @backlog @mobile @priority-low
  Scenario: Client storage that cannot be read says so and keeps the connections
    Given the phone cannot read its storage
    When the user opens client storage
    Then the user is told storage is unavailable and to restart the app
    And clearing caches is not offered
    And the paired environments and their credentials are untouched

  @mobile @priority-high
  Scenario: Environments saved by an earlier version of the app are still paired after updating
    Given the phone holds environments paired with an earlier version of the app
    When the user opens the updated app
    Then the same environments are paired on the phone
    And they are kept in the phone's current format

  @mobile
  Scenario: A damaged record of paired environments is discarded
    Given the phone's record of paired environments is damaged
    When the app starts
    Then the phone starts with no paired environments
    And the user is offered to add an environment

  @backlog @mobile @priority-low
  Scenario: The clear button says how much it will free
    Given the phone keeps 12 MB of cached data
    When the user opens client storage
    Then clearing caches offers to clear 12 MB

  @backlog @mobile @priority-low
  Scenario: Each environment tells the phone whether it is in front
    Given the phone is paired with "My MacBook" and "Office Mac"
    When the user opens the app
    Then "My MacBook" and "Office Mac" are told the phone is in front
    When the user switches away from the app
    Then "My MacBook" and "Office Mac" are told the phone is in the background

  @backlog @mobile @priority-low
  Scenario: The phone keeps telling its environments it is still there
    Given the phone is connected to "My MacBook"
    When about half a minute passes
    Then "My MacBook" is told again what the phone is showing
    And the report expires on "My MacBook" if the phone stops sending it

  @backlog @mobile @priority-low
  Scenario: A burst of changes is reported once
    Given the phone is connected to "My MacBook"
    When the user switches between several threads within a moment
    Then "My MacBook" receives one report of what the phone is showing

  @backlog @mobile @priority-low
  Scenario: The phone reports the status and checkout it is looking at
    Given the user is looking at "Fix checkout" and the checkout's source control status
    Then "My MacBook" is told the phone is following that checkout's status
    When the user leaves "Fix checkout"
    Then "My MacBook" is told the phone no longer follows it

  @backlog @mobile @priority-low
  Scenario: An environment that cannot be reached does not stop the other reports
    Given the phone is paired with "My MacBook" and "Office Mac"
    And "Office Mac" is unreachable
    When the phone reports what it is showing
    Then "My MacBook" still receives the report

  @backlog @mobile
  Scenario Outline: A screen the phone fails to draw offers a way out that fits where it was opened
    Given <screen> fails to draw
    Then the user is told "This screen couldn't be displayed"
    And the user is offered to try again, to copy the details and to "<exit>"

    Examples:
      | screen                                 | exit          |
      | a screen opened from another screen    | Go back       |
      | the home screen                        | Open settings |
      | a screen with nothing to go back to    | Return home   |

  @backlog @mobile
  Scenario: A screen that failed to draw is drawn again when the user tries again
    Given a screen failed to draw and the user is told so
    When the user chooses to try again
    Then the screen is drawn again from the start

  @backlog @mobile
  Scenario: A screen that failed to draw is drawn again when it is opened for something else
    Given the screen for "Fix checkout" failed to draw
    When the user opens the same screen for another thread
    Then the screen is drawn instead of the failure

  @backlog @mobile @priority-low
  Scenario: The details of a drawing failure can be copied for a bug report
    Given a screen failed to draw
    When the user copies the details
    Then the error and where it happened are on the clipboard
    And only the first line of the error is shown on the screen

  @backlog @mobile
  Scenario Outline: A failure in one pane of a tablet leaves the other panes working
    Given the tablet shows the thread list, a thread and its <pane>
    When the <pane> fails to draw
    Then the <pane> is replaced by "<title>" with a way to try again
    And the other panes keep working

    Examples:
      | pane      | title                              |
      | sidebar   | The sidebar couldn't be displayed  |
      | inspector | The inspector couldn't be displayed |

  # Upstream #22128: Android dialogs keep working after the activity is replaced.
  @backlog @mobile
  Scenario: Confirmations still appear after Android reopens the app's window
    Given Android replaced the app's window while the app was running
    When the user does something that asks for confirmation
    Then the confirmation appears and can be answered

  # Upstream #35072: at launch, mobile downloaded full provider skill and slash-command catalogs
  # and redundant provider lists from every saved environment (~475 KB each); mobile now requests
  # catalog digests and status deltas, loads skills and slash commands on demand when the composer
  # opens them, and delays usage refresh with omitProviders until the thread list is live.
  @backlog @mc @mobile
  Scenario: Mobile launch defers full provider catalogs until needed while staying compatible with older MCs
    Given the mobile app connects to its saved environments at launch
    When each environment sends its initial configuration and usage refresh
    Then the initial configuration sends provider catalog digests without full skill and slash-command lists
    And provider status updates send deltas rather than the full provider list
    And the launch usage refresh waits until the thread list is live and omits provider lists
    When the user opens the composer slash menu or a catalog digest changes
    Then the phone loads the current skills and slash commands on demand
    And an older MC that ignores the mobile flags still works with full payloads

  # Upstream #35683: a cold launch shows the cached thread rows with the first frame.
  @backlog @mobile
  Scenario: Cached threads appear as Home opens
    Given cached threads are ready within the 1.5-second startup allowance
    When the user launches the app from cold
    Then the first view of Home already lists those threads

  # Upstream #32330: a lost launch reply never restores an accepted first message.
  @mc @mobile @backlog-mobile @priority-high
  Scenario: A lost launch reply never restores an accepted first message
    Given the MC accepted a new thread's first message but the phone lost the reply
    When the phone reconnects and finds the thread
    Then the sent message appears once and the composer stays empty
