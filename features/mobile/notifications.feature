# Sources:
#   https://github.com/pingdotgg/t3code/pull/38913
#   https://github.com/pingdotgg/t3code/pull/15015
#   https://github.com/pingdotgg/t3code/pull/22084
#   https://github.com/pingdotgg/t3code/pull/24769
#   https://github.com/pingdotgg/t3code/pull/21307
#   https://github.com/pingdotgg/t3code/pull/11943
#   https://github.com/pingdotgg/t3code/pull/18604
#   https://github.com/pingdotgg/t3code/pull/13340
#   docs/user/mobile-notifications.md
#   packages/contracts/src/rpc.ts (hal-c2.registerPush, hal-c2.unregisterPush)
#   apps/mobile/src/features/agent-awareness/ (push registration, live activity arming, channels)
#   apps/mobile/src/features/settings/SettingsNotificationsRouteScreen.tsx
#   apps/mobile/modules/hal-c2-agent-notifications
#   apps/mobile/src/Stack.tsx (notification navigation)
#   https://github.com/pingdotgg/t3code/pull/12048
#   https://github.com/pingdotgg/t3code/pull/12052
#   https://github.com/pingdotgg/t3code/pull/21405
#   https://github.com/pingdotgg/t3code/pull/27699
#   https://github.com/pingdotgg/t3code/pull/24933
#   https://github.com/pingdotgg/t3code/pull/24079
# The @dropped scenarios were HAL-C2 Connect's relay push (and connections/agent-activity-publishing.feature);
# the MC now pushes through the user's UnifiedPush distributor. This file covers what the phone does with it.
# Delivery itself is the web-push plugin's (@plugin-web-push, features/plugins/web-push.feature):
# the core decides an alert is due, the plugin carries it to the phone. The @mc scenarios below
# run with that plugin on, as it ships.
#   https://github.com/pingdotgg/t3code/pull/26557

Feature: Push notifications and live agent activity
  A phone is told when an agent finishes, fails, needs approval or asks a question, and can
  follow ongoing work from the lock screen.

  Background:
    Given the phone is paired with "My MacBook"

  @mobile
  Scenario: Turning on device notifications registers the phone
    When the user turns on device notifications
    And the user allows notifications when the phone asks
    Then the user is told notifications are enabled

  @mobile
  Scenario: Refusing the system prompt leaves notifications off
    When the user turns on device notifications
    And the user refuses notifications when the phone asks
    Then the user is told notifications are disabled
    And the user is offered to open the system settings

  @mobile
  Scenario: Turning off device notifications goes through the system settings
    Given device notifications are on
    When the user turns off device notifications
    Then the phone's notification settings for HAL-C2 open

  # HAL-C2 Connect was removed; push no longer goes through a hosted relay.
  @dropped @mobile
  Scenario: A registration that fails says so and can be retried
    Given the relay rejects the phone's registration
    When the user turns on device notifications
    Then the user is told notifications could not be enabled
    When the user tries again
    Then the phone registers with the relay again

  # HAL-C2 Connect was removed; push no longer goes through a hosted relay.
  @dropped @mobile
  Scenario: Notifications require HAL-C2 Connect
    Given the user is signed out of HAL-C2 Connect
    When the user opens notification settings
    Then the user is asked to sign in to HAL-C2 Connect

  @mobile
  Scenario: An app build too old for notifications says so
    Given the installed app build cannot receive notifications
    When the user opens notification settings
    Then the user is told to install a newer app build

  @mobile
  Scenario Outline: The phone is alerted when an agent needs the user or is done
    Given device notifications are on
    And the app is in the background
    When an agent in "Fix checkout" <event>
    Then the phone shows an alert for "Fix checkout"

    Examples:
      | event                          |
      | finishes its turn              |
      | fails                          |
      | needs approval for a command   |
      | asks the user a question       |

  # Replaces the HAL-C2 Connect relay: the MC's web-push plugin pushes, through a distributor the user runs or picks.
  @mc @mobile @plugin-web-push
  Scenario Outline: The MC pushes alerts through the UnifiedPush distributor the user picked
    Given the user picked "ntfy" as the phone's UnifiedPush distributor
    And device notifications are on
    And the app is in the background
    When an agent in "Fix checkout" <event>
    Then "My MacBook" sends the alert to the phone's endpoint at that distributor
    And the phone shows an alert for "Fix checkout"
    And no HAL-C2-hosted service carries the alert

    Examples:
      | event                    |
      | finishes its turn        |
      | fails                    |
      | needs the user's input   |

  # Upstream #24769: a run that ended and was continued a moment later pushed "completed", and
  # pushed it again when the work really finished.
  @mc @mobile @backlog-mobile @priority-high
  Scenario Outline: A finished turn is pushed only once the thread has stayed done
    Given device notifications are on and the app is in the background
    When an agent in "Fix checkout" finishes its turn and <then> within 5 seconds
    Then <pushed>

    Examples:
      | then                         | pushed                                              |
      | the next run starts          | no alert says "Fix checkout" completed              |
      | nothing more happens         | one alert says "Fix checkout" completed             |
      | the thread settles           | one alert says "Fix checkout" completed             |

  # Upstream #24769
  @mc @mobile @backlog-mobile
  Scenario: A failed run is pushed at once
    Given device notifications are on and the app is in the background
    When an agent in "Fix checkout" fails
    Then the alert is pushed without waiting

  # The MC pushes on its own, so a restart must not replay work it already reported.
  # Upstream #13340: stopped the server replaying old agent alerts on restart
  @mc @mobile @plugin-web-push
  Scenario: A restarted MC does not alert about work that finished before it started
    Given "My MacBook" has several threads whose turns finished days ago
    And device notifications are on
    When the MC starts
    Then no alert is pushed for those threads

  # What a machine had when it joined the cluster is not news either, but its first
  # finished turn is, even when it joined with no threads at all.
  # The phone's runner has no step that joins a machine to the cluster yet (#722);
  # the MC's half runs under features/mc.
  @mc @mobile @backlog-mobile @plugin-web-push
  Scenario: A machine that joins the cluster with no threads alerts about its first finished turn
    Given device notifications are on
    And "Studio" joins the cluster with no threads
    When the first thread on "Studio" finishes its turn
    Then the phone shows an alert for "First on Studio"

  @mobile
  Scenario: Tapping an alert opens the thread
    Given the phone shows an alert for "Fix checkout"
    When the user taps the alert
    Then "Fix checkout" is shown

  @mobile
  Scenario: Tapping an alert when the app was not running opens the thread with home behind it
    Given the app is not running
    And the phone shows an alert for "Fix checkout"
    When the user taps the alert
    Then "Fix checkout" is shown
    And going back returns to the home screen

  # Upstream #22084: a tapped alert was marked handled before the app moved to the thread, so a
  # move that failed was never retried and the alert was cleared unopened.
  @backlog @mobile
  Scenario: A tapped alert the app could not open yet still opens its thread
    Given the user tapped an alert for "Fix checkout" before the app could show threads
    When the app is ready to show threads
    Then "Fix checkout" is shown
    And the alert is cleared only once it has been opened

  @mobile
  Scenario: No alert is shown while the app is open
    Given device notifications are on
    And the app is in the foreground
    When an agent in "Fix checkout" finishes its turn
    Then the phone shows no alert

  @mobile
  Scenario: Reading the thread on another device does not silence the phone
    Given device notifications are on
    And the user is reading "Fix checkout" on the desktop
    When an agent in "Fix checkout" finishes its turn
    Then the phone shows an alert for "Fix checkout"

  # HAL-C2 Connect was removed; push no longer goes through a hosted relay.
  @dropped @mobile
  Scenario: An environment that does not publish activity sends no alerts
    Given "Office Mac" does not publish agent activity
    When an agent on "Office Mac" finishes its turn
    Then the phone shows no alert

  # HAL-C2 Connect was removed; push no longer goes through a hosted relay.
  @dropped @mobile
  Scenario: A directly paired environment alone gives no background alerts
    Given the phone reaches "Home Server" only over the local network
    And the app is in the background
    When an agent on "Home Server" finishes its turn
    Then the phone shows no alert

  @mobile
  Scenario: Sending work from the phone starts a live activity
    Given live activity updates are on
    When the user sends a message in "Fix checkout"
    Then the lock screen shows that agent work is in progress

  # Upstream #11943: an idle live activity ends once its 15-minute display window is over.
  @mobile
  Scenario: The live activity follows the agent and shows the result
    Given the lock screen shows agent work in progress for "Fix checkout"
    When the agent finishes its turn
    Then the lock screen shows that the agent work completed
    And the result stays visible for up to 15 minutes

  # Upstream #21405: updates to the live activity are held back to one every 15 seconds, so it
  # could say "Connecting" for a whole turn; a change of what the work is doing is not held.
  @backlog @mc @mobile
  Scenario: The live activity shows a change of phase at once
    Given the lock screen shows "Fix checkout" connecting
    When the agent in "Fix checkout" starts working a second later
    Then the lock screen shows it working without waiting for the next update
    But a change of only its elapsed time waits for the next update

  # Upstream #27699: Android showed both an alert and a Done card for one finished turn.
  @backlog @mobile
  Scenario Outline: One finished turn shows one notification on Android
    Given alerts for finished turns are <alerts> on an Android phone
    And the phone was showing agent work in progress for "Fix checkout"
    When the agent in "Fix checkout" finishes its turn
    Then the phone shows <shown>
    And a repeated or late delivery of that turn's update does not bring a second one back

    Examples:
      | alerts | shown                                 |
      | on     | the alert, and no Done card beside it |
      | muted  | the Done card                         |

  # Upstream #21307: ended Live Activities stayed on the lock screen after opening the app or signing out.
  @backlog @mobile @priority-low
  Scenario: An ended live activity is cleared when the user opens the app or signs out
    Given the lock screen still shows a live activity whose agent work completed
    When the user opens the app or signs out
    Then that live activity is removed
    And a live activity for agent work still running stays

  # Upstream #18604: a settled thread kept its Done row; settling now removes it, and
  # unsettling does not send another Done alert.
  @backlog @mc @mobile
  Scenario: Settling a finished thread takes it off the live activity
    Given the lock screen shows "Fix checkout" as done and "Add search" as running
    When the user settles "Fix checkout"
    Then the lock screen shows only "Add search"
    When the user unsettles "Fix checkout"
    Then no new alert says "Fix checkout" is done

  @mobile
  Scenario: Only one live activity is shown per phone
    Given the lock screen shows agent work in progress for "Fix checkout"
    When the user sends a message in "Add search"
    Then the lock screen shows a single card covering both threads

  # Upstream #38913: the screen reported success while the phone had failed to save the choice, so the
  # phone and the servers disagreed.
  @backlog @mobile @priority-low
  Scenario: A live activity setting the phone cannot save is not reported as changed
    Given live activity updates are on
    And the phone cannot save its settings
    When the user turns live activity updates off
    Then the user is told the change failed
    And live activity updates are still on, on the phone and for "My MacBook"

  # HAL-C2 Connect was removed; push no longer goes through a hosted relay.
  @dropped @mobile
  Scenario: No live activity starts when the environment does not publish activity
    Given "My MacBook" does not publish agent activity
    When the user sends a message in "Fix checkout"
    Then no live activity starts

  @mobile
  Scenario: The user turns live activity updates off and on
    Given live activity updates are on
    When the user turns live activity updates off
    Then sending work starts no live activity
    When the user turns live activity updates on
    Then sending work starts a live activity

  @mobile
  Scenario: Dismissing the Android activity card keeps alerts on
    Given the user is on an Android phone
    And the ongoing agent activity card is showing
    When the user dismisses the card
    Then the card is gone
    And alerts still arrive when an agent finishes

  @mobile
  Scenario: Android 16 promotes ongoing activity to a live update
    Given the user is on an Android 16 phone
    When the user sends a message in "Fix checkout"
    Then the agent activity is shown as a live update
    And the user is offered the live update settings

  # Likely already implemented: apps/mobile/src/features/settings/SettingsNotificationsRouteScreen.tsx
  # HAL-C2 Connect was removed; push no longer goes through a hosted relay.
  @dropped @mobile
  Scenario: A build without HAL-C2 Connect says notifications are unavailable
    Given the installed app build was made without HAL-C2 Connect
    When the user opens notification settings
    Then the user is told notifications require HAL-C2 Connect in this build

  # HAL-C2 Connect was removed; push no longer goes through a hosted relay.
  @dropped @mobile
  Scenario: Device notifications show as on only when the phone is allowed and registered
    Given the system allows HAL-C2 notifications
    And the relay has not registered the phone
    When the user opens notification settings
    Then device notifications are shown as off
    When the relay registers the phone
    Then device notifications are shown as on

  @mobile
  Scenario: Allowing notifications in the system settings is noticed on return
    Given the system blocks HAL-C2 notifications
    When the user allows HAL-C2 notifications in the system settings
    And the user returns to the app
    Then notification settings show the phone as allowed

  # HAL-C2 Connect was removed; push no longer goes through a hosted relay.
  @dropped @mobile
  Scenario: Live activity updates ask the user to sign in first
    Given the user is signed out of HAL-C2 Connect
    When the user turns live activity updates on
    Then the user is told live activity updates need HAL-C2 Connect to be delivered
    And the user can continue to sign in

  # HAL-C2 Connect was removed; push no longer goes through a hosted relay.
  @dropped @mobile
  Scenario: A live activity preference left on after signing out can be turned off
    Given the user is signed out of HAL-C2 Connect
    And live activity updates were left on
    When the user turns the live activity preference off
    Then live activity updates stay off the next time the user signs in

  # HAL-C2 Connect was removed; push no longer goes through a hosted relay.
  @dropped @mobile
  Scenario Outline: Turning on live activity updates says how many environments are linked
    Given the phone has <count> environments
    When the user turns live activity updates on
    Then the user is told <message>

    Examples:
      | count | message                                                       |
      | 0     | updates are on and adding an environment starts them          |
      | 1     | 1 environment is linked for agent activity updates            |
      | 3     | 3 environments are linked for agent activity updates          |

  @mobile
  Scenario: Ongoing activity on Android needs notification permission
    Given the user is on an Android phone
    And the system blocks HAL-C2 notifications
    When the user turns live activity updates on
    Then the user is told notification permission is needed
    And the user is offered to open the system settings
    And live activity updates stay off

  # HAL-C2 Connect was removed; push no longer goes through a hosted relay.
  @dropped @mobile
  Scenario: Live activity updates that cannot be turned on stay off
    Given the relay cannot be reached
    When the user turns live activity updates on
    Then the user is told live activity updates are unavailable
    And live activity updates stay off

  # HAL-C2 Connect was removed; push no longer goes through a hosted relay.
  @dropped @mobile
  Scenario: Live activity updates that cannot be turned off stay on
    Given live activity updates are on
    And the relay cannot be reached
    When the user turns live activity updates off
    Then live activity updates stay on

  # HAL-C2 Connect was removed; push no longer goes through a hosted relay.
  @dropped @mobile
  Scenario: Live activity updates turned on before the phone is registered start later
    Given the relay rejects the phone's registration
    When the user turns live activity updates on
    Then the user is told the phone could not be registered yet
    And live activity updates start once registration succeeds

  @mobile
  Scenario: Coming back to the app repairs a live activity that drifted
    Given the lock screen shows work in progress for a turn that already ended
    When the user opens the app
    Then the lock screen shows the current state of the agent work

  @mobile
  Scenario: Opening the app while no agent is working starts no lock screen card
    Given live activity updates are on
    And no agent is working in any environment
    When the user opens the app
    Then the lock screen shows no agent activity

  @mobile
  Scenario: Opening the app while an agent started elsewhere is working shows its card
    Given live activity updates are on
    And an agent in "Fix checkout" was started from the desktop and is working
    When the user opens the app
    Then the lock screen shows that agent work is in progress for "Fix checkout"

  # HAL-C2 Connect was removed; push no longer goes through a hosted relay.
  @dropped @mobile
  Scenario: Opening the app again with nothing changed does not register the phone again
    Given the relay has registered the phone for this account
    And the notification settings have not changed
    When the user closes and opens the app
    Then the phone is not registered with the relay a second time

  # HAL-C2 Connect was removed; push no longer goes through a hosted relay.
  @dropped @mobile
  Scenario Outline: The phone is registered again when what the relay knows about it changes
    Given the relay has registered the phone for this account
    When <change>
    Then the phone is registered with the relay again

    Examples:
      | change                                      |
      | the system gives the phone a new push token |
      | the user signs in with another account      |
      | the app is updated to a new version         |
      | the user changes the live activity setting  |

  # HAL-C2 Connect was removed; push no longer goes through a hosted relay.
  @dropped @mobile
  Scenario: A later registration that fails does not turn notifications off
    Given the relay has registered the phone for this account
    And the relay cannot be reached
    When the app tries to register the phone again
    Then device notifications are still shown as on

  # HAL-C2 Connect was removed; push no longer goes through a hosted relay.
  @dropped @mobile
  Scenario: Signing in on a phone with notifications already allowed registers it without asking
    Given the system already allows HAL-C2 notifications
    And the user is signed out of HAL-C2 Connect
    When the user signs in to HAL-C2 Connect
    Then the phone is registered with the relay
    And the user is not asked for notification permission again

  @mobile
  Scenario Outline: A tapped alert that does not name a thread opens nothing
    Given the phone shows an alert whose link <problem>
    When the user taps the alert
    Then the app stays where it was
    And no error is shown

    Examples:
      | problem                                      |
      | points outside HAL-C2                        |
      | is malformed                                 |
      | names neither an environment nor a thread    |

  @mobile
  Scenario: An alert whose link is unusable still opens the thread it names
    Given the phone shows an alert for "Fix checkout" whose link is not a thread link
    But the alert names the environment and the thread
    When the user taps the alert
    Then "Fix checkout" is shown

  @mobile
  Scenario: One tap on an alert opens the thread once
    Given the app was not running
    And the phone shows an alert for "Fix checkout"
    When the user taps the alert
    Then "Fix checkout" is shown once
    And going back does not show "Fix checkout" again

  # HAL-C2 Connect was removed; push no longer goes through a hosted relay.
  @dropped @mobile
  Scenario: Signing out ends lock screen activity and stops alerts
    Given the lock screen shows agent work in progress
    When the user signs out of HAL-C2 Connect
    Then the lock screen activity ends
    And the phone stops receiving alerts

  # What replaces signing out: forgetting the environment. An MC that is offline then never
  # hears it, so the phone also stops being able to read what it pushes.
  @mobile
  Scenario: Forgetting the environment ends lock screen activity and stops its alerts
    Given the lock screen shows agent work in progress for "Fix checkout"
    When the user removes "My MacBook" and confirms
    Then the lock screen activity ends
    And "My MacBook" no longer pushes to the phone
    When the app goes to the background
    And "My MacBook" pushes an alert to the phone as it was registered
    Then the phone shows no alert

  @mobile
  Scenario: A force-stopped Android app receives alerts again once reopened
    Given the user force-stopped the app on Android
    When an agent finishes its turn
    Then the phone shows no alert
    When the user opens the app
    Then later alerts arrive again

  @mobile
  Scenario: An alert that reaches the phone more than ten minutes late is not shown
    Given device notifications are on
    And the app is in the background
    When an agent in "Fix checkout" finishes its turn
    And the alert reaches the phone more than ten minutes after that
    Then the phone shows no alert

  @mobile
  Scenario: An alert delivered twice is shown only once
    Given device notifications are on
    And the app is in the background
    When an agent in "Fix checkout" finishes its turn
    And the same alert is delivered again
    Then the phone shows one alert for "Fix checkout"

  @mobile
  Scenario: Alerts stay off while the system has blocked HAL-C2 notifications
    Given device notifications are on
    And the app is in the background
    And the system has blocked notifications for HAL-C2
    When an agent in "Fix checkout" finishes its turn
    Then the phone shows no alert

  @mobile
  Scenario: A running agent's card ends when two hours pass without an update
    Given the lock screen shows agent work in progress for "Fix checkout"
    When two hours pass without a new update
    Then the lock screen activity ends

  @mobile
  Scenario: A status update that arrives after a newer one does not roll the card back
    Given the lock screen shows that the agent work in "Fix checkout" completed
    When an older update saying the work is still running arrives late
    Then the lock screen still shows that the agent work completed

  @mobile
  Scenario: A new run shows its card again after the user dismissed the last one
    Given the user dismissed the agent activity card for "Fix checkout"
    When the agent starts a new turn in "Fix checkout"
    Then the ongoing agent activity card is shown again

  @mobile
  Scenario: Repeated updates for a dismissed run do not bring its card back
    Given the user dismissed the agent activity card for "Fix checkout"
    When the finished update for "Fix checkout" is delivered again
    Then no agent activity card is shown

  @mobile
  Scenario: Activity card updates make no sound while alerts do
    Given the user is on an Android phone
    And the ongoing agent activity card is showing
    When the agent's status changes
    Then the card updates without a sound
    And alerts for finished agents still make a sound

  @mobile
  Scenario Outline: A card that needs the user offers the action that answers it
    Given the agent in "Fix checkout" <state>
    And the ongoing agent activity card is showing
    Then the card offers "<action>"
    When the user taps "<action>" on the card
    Then "Fix checkout" is shown

    Examples:
      | state                            | action  |
      | is waiting for approval          | Approve |
      | is asking the user a question    | Answer  |

  @mobile
  Scenario: An alert that arrived while the app was open does not appear after it is closed
    Given device notifications are on
    And the app is in the foreground
    When an agent in "Fix checkout" finishes its turn
    And the app goes to the background
    And the same alert is delivered again
    Then the phone shows no alert

  @mobile
  Scenario: An alert dropped while notifications were blocked is shown after the user allows them
    Given device notifications are on
    And the app is in the background
    And the system has blocked notifications for HAL-C2
    When an agent in "Fix checkout" finishes its turn
    And the user allows HAL-C2 notifications in the system settings
    And the same alert is delivered again
    Then the phone shows an alert for "Fix checkout"

  @mc @mobile @plugin-web-push
  Scenario: A grouped alert names every thread it covers
    Given device notifications are on
    And the app is in the background
    When agents in five threads finish their turns together
    Then the phone shows one alert titled "5 agents finished"
    And the alert lists the title of each of the five threads
    And a repeat delivery of that alert does not change it

  @mobile
  Scenario Outline: The activity card sums up several threads in its title
    Given the ongoing agent activity card covers <threads>
    Then the card is titled "<title>"

    Examples:
      | threads                                         | title             |
      | one thread waiting for approval and others working | 1 needs you    |
      | two threads waiting for approval or answers      | 2 need you        |
      | three threads working                            | 3 working         |
      | two threads working and one failed               | 1 failed          |
      | two threads finished and one failed              | Finished, 1 failed |
      | three threads finished                           | All finished      |

  @mobile
  Scenario: The activity card counts its threads under the title
    Given the ongoing agent activity card covers two working threads in "shop"
    Then the card says "shop" and that two are active

  @mobile
  Scenario: The activity card for one thread names it and its project
    Given the ongoing agent activity card covers only "Fix checkout" in "shop"
    Then the card is titled "Fix checkout"
    And the card says "shop" beside its status
    And the card shows no progress bar

  @mobile
  Scenario: The activity card lists every thread with its status in front
    Given the ongoing agent activity card covers five threads in different states
    When the user expands the card
    Then each thread is listed on its own line with its status before its title
    And a thread's project is named when the threads are from different projects

  @mobile
  Scenario: The activity card shows no clock
    Given the ongoing agent activity card is showing
    When a thread is renamed while its approval is waiting
    Then the card shows no time and no running timer

  @mobile
  Scenario Outline: The live update chip says what the agent wants
    Given the user is on an Android 16 phone
    And the live update covers <state>
    Then the live update chip reads "<chip>"

    Examples:
      | state                               | chip    |
      | one agent working                   | Working |
      | an agent waiting for approval       | Approve |
      | an agent asking a question          | Answer  |
      | an agent waiting for an update      | Waiting |
      | two agents working                  | 2 live  |
      | ten agents working                  | 9+ live |

  @mobile
  Scenario: A finished activity card can be swiped away and has no buttons
    Given the ongoing agent activity card shows that the agent work completed
    Then the card can be swiped away
    And tapping the card opens "Fix checkout"
    And the card offers no buttons
    And the card shows no live update chip

  @mobile
  Scenario: Android before 16 shows the activity card as an ordinary ongoing notification
    Given the user is on an Android 15 phone
    When the user sends a message in "Fix checkout"
    Then the agent activity is shown as an ongoing notification
    And the user is not offered the live update settings

  @mobile
  Scenario: Alerts and ongoing activity can be silenced separately in the system settings
    Given the user is on an Android phone
    When the user opens the notification settings of HAL-C2 in the system settings
    Then "Agent alerts" and "Ongoing agent activity" are listed as separate categories

  @mobile
  Scenario: Alerts and the activity card keep their text private while the phone is locked
    Given the user is on an Android phone
    And the phone hides sensitive notification content on the lock screen
    When an agent in "Fix checkout" finishes its turn
    Then the lock screen does not show the thread's title or text

  # HAL-C2 Connect was removed; push no longer goes through a hosted relay.
  @dropped @mobile
  Scenario: Switching accounts removes the previous account's cards and ignores its late alerts
    Given the lock screen shows agent work in progress for "Fix checkout"
    When the user signs in with another account
    Then the previous account's cards and alerts are gone
    When an alert for the previous account arrives
    Then the phone shows no alert

  @mobile
  Scenario: An update stamped far in the future is ignored and does not hold back later ones
    Given device notifications are on
    When an update arrives that is dated an hour ahead
    Then the phone shows nothing for it
    When a current update arrives for "Fix checkout"
    Then the phone shows it

  # New behaviour: the React Native app has no per-thread mute.
  @mc @mobile @plugin-web-push
  Scenario: The user mutes alerts for one thread
    Given device notifications are on
    When the user mutes alerts for "Fix checkout"
    And an agent in "Fix checkout" finishes its turn
    Then the phone shows no alert

  @mc @mobile @plugin-web-push
  Scenario: The user unmutes a thread
    Given alerts for "Fix checkout" are muted
    When the user unmutes "Fix checkout"
    And an agent in "Fix checkout" finishes its turn
    Then the phone shows an alert for "Fix checkout"

  # New behaviour: the React Native app has no quiet hours; it relies on system focus modes.
  @mc @mobile @plugin-web-push
  Scenario: Alerts wait during quiet hours
    Given the user set quiet hours from 22:00 to 07:00
    When an agent finishes its turn at 23:00
    Then the phone shows no alert until 07:00

  @mc @mobile @plugin-web-push
  Scenario: Approval requests break through quiet hours when the user allows it
    Given the user set quiet hours that let approval requests through
    When an agent needs approval during quiet hours
    Then the phone shows an alert

  # Upstream #12048: stacked agent alerts by thread on both platforms
  @backlog @mobile
  Scenario: Agent alerts stack by thread
    Given a thread sends many alerts
    Then they group into one stack for that thread
    And other threads' alerts are not pushed out of the notification list

  # Upstream #12052: Android suppresses only the on-screen thread's alert
  @backlog @mobile
  Scenario: Only the open thread's alert is suppressed
    Given the app is in the foreground on a thread
    When alerts arrive for that and other threads
    Then only the open thread's alert is suppressed

  # Upstream #24933: on Android, muting the Agent alerts channel kept the phone from registering
  # and dropped the ongoing activity with it. Alerts and ongoing activity are separate channels.
  @backlog @mobile
  Scenario: Muting agent alerts on Android keeps the ongoing activity and its result
    Given the user is on an Android phone
    And the user has muted the "Agent alerts" channel in the system settings
    When the user sends a message in "Fix checkout" and the agent finishes
    Then the ongoing activity card follows the agent and ends showing "Done"
    And no separate alert is shown for the finished turn

  # Upstream #24933: a finished activity fell out of its live update into the plain notification list.
  @backlog @mobile @priority-low
  Scenario: A finished activity on Android 16 stays a live update until dismissed
    Given the user is on an Android 16 phone
    When the agent in "Fix checkout" finishes
    Then the live update shows its "Done" result with a Dismiss action
    And it stays a live update until the user dismisses it or 15 minutes pass

  # Upstream #24079: a delegated subagent waiting on an approval left the phone showing "Agent is
  # working", or nothing once the parent's turn had ended.
  @mc @mobile @backlog-mobile @plugin-web-push
  Scenario: A subagent waiting on an approval alerts the phone for the thread that started it
    Given the agent in "Fix checkout" delegated a task to a subagent
    When the subagent stops to ask for an approval
    Then the phone is alerted "Approval needed" for "Fix checkout"
    And the alert is not repeated while that same request waits

  # Upstream #15015: unrelated activity never repeats a completion alert.
  @backlog @mc @mobile
  Scenario: Unrelated activity never repeats a completion alert
    Given the phone already announced a finished thread
    When another thread changes or a subagent disappears
    Then the phone receives no second alert for the finished thread

  # Upstream #26557: when OS notification permission was granted but fetching a push token failed,
  # registration sent notificationsEnabled: false and still reported "Notifications enabled" on a
  # fresh device, or disabled notifications on an already-registered device during refresh.
  @backlog @mobile
  Scenario: Push-token lookup failures do not misreport or disable notifications
    Given notification permission is granted on the phone
    When reading the device push token fails during initial registration
    Then settings do not claim notifications are enabled without a valid push token
    When reading the device push token fails transiently on an already-registered device
    Then the device keeps its previously registered push token and notifications remain enabled
