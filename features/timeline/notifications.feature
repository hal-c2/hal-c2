# Sources:
#   https://github.com/pingdotgg/t3code/pull/36726
#   https://github.com/pingdotgg/t3code/pull/27458
#   https://github.com/pingdotgg/t3code/pull/25866
#   https://github.com/pingdotgg/t3code/pull/24313
#   https://github.com/pingdotgg/t3code/pull/17540
#   https://github.com/pingdotgg/t3code/pull/22520
#   https://github.com/pingdotgg/t3code/pull/29146
#   https://github.com/pingdotgg/t3code/pull/32719
#   https://github.com/pingdotgg/t3code/pull/32520
#   apps/web/src/components/ThreadNotificationCoordinator.tsx (titles, transitions only, archived threads skipped, toast only when focused elsewhere, Open thread, badge)
#   apps/web/src/threadNotifications.ts (notification modes, sounds, badge)
#   apps/web/src/shell/ShellToastBridge.tsx
#   packages/qml/HalC2/Bricks/Notifications.qml (in-app alert cards, dismiss, actions)
#   apps/desktop-qt/tests/tst_Notifications.qml
#   apps/desktop-qt/tests/tst_Scenarios.qml (notification scenarios)
#   apps/tui/src/host/notificationsState.ts (alerts kept until opened or dismissed), apps/tui/qml/HalC2/Tui/Notifications.qml (newest rows, +N more)
#   apps/desktop-qt/src/native/AlertController.cpp (which thread changes alert, and how; muted threads)
#   apps/desktop-qt/src/NativeNotifications.cpp (the desktop's notification service)
#   apps/desktop-qt/tests/native/tst_NativeNotifications.cpp (clicks keep their thread, one alert per thread, disabling closes alerts)
#   apps/desktop-qt/tests/native/features/AlertSteps.cpp
#   packages/contracts/src/settings.ts (notificationMode, inAppNotificationsEnabled)
#
#   https://github.com/pingdotgg/t3code/pull/33585
# The desktop raises its alerts itself (AlertController); the page's coordinator stays off in
# the shell. The TUI shows in-app alerts only (apps/tui/src/host/notificationsState.ts). Mobile
# push lives in docs/user/mobile-notifications.md and is out of scope. The desktop and the TUI
# mute the shown thread's alerts from the palette ("Mute alerts for this thread"), on that
# device only (apps/tui/src/host/mutedThreads.ts); the phone's version is in
# mobile/notifications.feature.

Feature: Alerts when a thread needs the user
  The user runs agents in the background. HAL-C2 tells them when a thread finishes
  or is waiting on them, without alerting for the thread they are already looking at.

  Background:
    Given a connected environment with the project "shop"
    And the user has alerts turned on

  @desktop
  Scenario Outline: A thread that changes state raises an alert
    Given the thread "Tax fix" is working in the background
    When the thread <change>
    Then the user is alerted "<title>" for "Tax fix"

    Examples:
      | change                              | title               |
      | completes                           | Thread completed    |
      | asks for approval                   | Approval needed     |
      | asks the user a question            | Input needed        |
      | fails                               | Thread failed       |
      | stops at the provider's usage limit | Usage limit reached |

  @desktop
  Scenario: Threads that finished before the user connected do not alert
    Given "Tax fix" completed while the client was closed
    When the user opens the client
    Then no alert is raised for "Tax fix"

  @desktop
  Scenario: The thread being viewed does not raise an in-app alert
    Given the user is looking at "Tax fix"
    When "Tax fix" completes
    Then no in-app alert is shown for "Tax fix"

  @desktop
  Scenario: The user opens a thread from its alert
    Given an in-app alert says "Tax fix" needs approval
    When the user opens the thread from the alert
    Then "Tax fix" is shown
    And the alert is gone

  @desktop
  Scenario: The user dismisses an in-app alert
    Given an in-app alert says "Tax fix" completed
    When the user dismisses the alert
    Then the alert is gone
    And "Tax fix" is not opened

  @desktop
  Scenario Outline: The alert setting decides between a system notification and a sound
    Given alerts are set to "<mode>"
    When a background thread completes
    Then a system notification is <notification>
    And a sound is <sound>

    Examples:
      | mode                     | notification | sound      |
      | Off                      | not shown    | not played |
      | Notifications only       | shown        | not played |
      | Sound only               | not shown    | played     |
      | Notifications with sound | shown        | played     |

  # Upstream #17540: threads that finish together play one completion sound.
  @backlog @desktop @priority-low
  Scenario: Threads finishing together play one sound
    Given alerts are set to "Sound only"
    When three background threads complete at the same moment
    Then one completion sound is played
    And a thread that asks for approval right after still plays its sound

  # Upstream #29146: completion alerts waited two seconds, and the sound was loaded only when it
  # first had to play. An alert may now come before an automatic continuation starts.
  @backlog @shared @priority-low
  Scenario: The completion sound plays as soon as the thread completes
    Given alerts are set to "Sound only"
    When a background thread completes
    Then the completion sound plays at once, the first time too
    And reconnecting does not play it again

  @desktop
  Scenario: Clicking a system notification opens its own thread
    Given system notifications were shown for "Tax fix" and then for "Docs"
    When the user clicks the older notification
    Then "Tax fix" is shown

  @desktop
  Scenario: Clicking a system notification opens its thread in the window last used
    Given system notifications were shown for "Tax fix" and then for "Docs"
    And the user last used a second window
    When the user clicks the older notification
    Then the second window shows "Tax fix" and comes to the front
    And the first window stays where it was

  # Upstream #22520: on Windows a completion notification moved to Notification Center after
  # about seven seconds, and clicking it there did nothing.
  @backlog @desktop @priority-low
  Scenario Outline: On Windows a completion notification stays until it is handled
    Given the app runs on Windows
    When "Tax fix" <change> while the user is in another app
    Then its system notification <stays>

    Examples:
      | change              | stays                                                     |
      | completes           | stays on screen until the user clicks or dismisses it     |
      | needs an answer     | goes away after the usual time, as another device may answer it |

  @desktop
  Scenario: A newer alert for a thread replaces its older one
    Given a system notification says "Tax fix" completed
    When "Tax fix" then asks for approval
    Then only one system notification is shown for "Tax fix"
    And it says "Tax fix" needs approval

  @desktop
  Scenario: Turning system notifications off clears the ones on screen
    Given system notifications are shown for two threads
    When the user turns system notifications off
    Then both notifications are closed
    And clicking a notification that was already on its way opens nothing

  @desktop
  Scenario: A system notification is not shown without permission
    Given the operating system has not allowed notifications
    When a background thread completes
    Then no system notification is shown
    And the in-app alert and sound still follow the user's settings

  @desktop
  Scenario: Coming back to the window clears its system notifications
    Given a system notification says "Tax fix" completed
    When the user comes back to the window
    Then no system notification is shown

  @desktop
  Scenario: Threads that finished while the connection was down do not alert
    Given the thread "Tax fix" is working in the background
    And the MC holds back its snapshot
    And the MC drops the connection
    And the shell reconnects to the MC
    And "Tax fix" completes
    When the MC sends its snapshot
    Then no alert is raised for "Tax fix"

  @desktop
  Scenario Outline: Threads of other environments alert like the MC's own
    Given the thread "Tax fix" is working in the background on <where>
    When the thread completes
    Then the user is alerted "Thread completed" for "Tax fix"

    Examples:
      | where                     |
      | another MC of the cluster |

    # MCs join only by clustering (connections/links.feature).
    @dropped
    Examples:
      | where                |
      | a linked environment |

  @desktop
  Scenario: A notification's action runs it
    Given the notification "Update ready" offers "Restart"
    When the user chooses "Restart"
    Then the "Restart" action of "Update ready" runs

  @desktop
  Scenario: Dismissing the last notification hides the notifications
    Given the only notification is "Copied"
    When the user dismisses "Copied"
    Then "Copied" is dismissed
    And no notifications are shown

  @desktop @tui
  Scenario: The user mutes alerts for one thread
    Given the thread "Tax fix" is working in the background
    When the user mutes alerts for "Tax fix"
    And "Tax fix" finishes its turn
    Then no alert is raised for "Tax fix"
    And alerts for other threads in "shop" still arrive

  @desktop @tui
  Scenario: The user unmutes a thread
    Given alerts for "Tax fix" are muted
    When the user unmutes "Tax fix"
    And "Tax fix" finishes its turn
    Then an alert for "Tax fix" is raised


  @tui
  Scenario: More alerts than fit are kept, not dropped
    Given 5 threads have finished in the background
    Then all 5 alerts are kept
    And 3 alerts are shown with "+2 more alerts"
    When the user clicks "+2 more alerts"
    Then the notifications list offers all 5 alerts

  # Upstream #32719: a new request that replaced a pending one sent no notification.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A request that replaces a pending one notifies the user
    Given an agent out of view is waiting for the user to approve a command
    When the agent replaces it with a new request
    Then the user is notified of the new request

  # Upstream #32520: every line from a Claude monitor woke the thread with a completion alert.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A monitor's output does not alert on every line
    Given Claude watches a command with a monitor
    When the monitor wakes the thread with each new line
    Then the user gets no completion alert for those wakes

  # The MC says what started a thread's latest run when the user did not (`latestRunWokenBy`).
  @shared @backlog-desktop @backlog-mobile
  Scenario Outline: The alert for a run the user did not start says what started it
    Given the thread "Tax fix" is working in the background on a run started by <cause>
    When "Tax fix" finishes its turn
    Then the alert for "Tax fix" says it was <cause>

    Examples:
      | cause               |
      | a pull request      |
      | a delegated task    |
      | a scheduled task    |
      | a restart of the MC |

  # An older client reads a cause added later as an automatic run.
  @shared @backlog-desktop @backlog-mobile
  Scenario: The alert for a run started by something the client does not know says it was automatic
    Given the thread "Tax fix" is working in the background on a run started by something new
    When "Tax fix" finishes its turn
    Then the alert for "Tax fix" says it was something automatic

  # Upstream #25866: queuing another message on a thread waiting for approval or input re-announced the same pending request.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A pending approval or input request is announced once while waiting
    Given thread "t1" is waiting on an approval or input request and has announced it
    When another message is queued onto "t1" while that same request is still waiting
    Then HAL-C2 does not re-announce that pending request

  # Upstream #24313: opening a thread left its earlier in-app notification toasts lingering on screen.
  @backlog @desktop
  Scenario: Opening a thread dismisses its in-app notification toasts
    Given an in-app notification toast is showing for thread "t1" alongside a toast for thread "t2"
    When the user opens "t1" from the sidebar or by keyboard shortcut
    Then the toast for "t1" is dismissed
    And the toast for "t2" stays visible

  # Upstream #33585: when a delegated background agent requested a user-only secret or link card, the parent thread did not raise an Input needed notification or waiting_for_input status.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A delegated subagent requesting a user-only secret or link notifies the parent thread
    Given a thread has a delegated background agent that requests a user-only secret or link card
    Then the parent thread surfaces an "Input needed" notification and publishes a waiting-for-input status
    And ordinary delegated questions that route to the parent agent do not trigger a user notification

  # Upstream #36726: removing an environment left stale in-app notification toasts for that
  # environment's threads visible on screen.
  @backlog @desktop @priority-low
  Scenario: Removing an environment dismisses any open notification toasts for its threads
    Given an in-app notification toast is visible for a thread in the environment "staging"
    When the user removes the environment "staging"
    Then all notification toasts belonging to "staging" are dismissed immediately

  # Upstream #27458: a snoozed thread that finished its work still triggered a completion
  # notification, interrupting the user despite being snoozed.
  @backlog @desktop @mobile
  Scenario: Snoozed threads do not send completion notifications
    Given the thread "Tax fix" is snoozed while finishing a background turn
    When "Tax fix" completes
    Then no completion toast or system notification is raised for "Tax fix"
