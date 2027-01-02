# Sources:
#   https://github.com/pingdotgg/t3code/pull/37554
#   https://github.com/pingdotgg/t3code/pull/38663
#   https://github.com/pingdotgg/t3code/pull/33852
#   https://github.com/pingdotgg/t3code/pull/37011
#   https://github.com/pingdotgg/t3code/pull/23205
#   https://github.com/pingdotgg/t3code/pull/17648
#   https://github.com/pingdotgg/t3code/pull/21401
#   https://github.com/pingdotgg/t3code/pull/25809
#   apps/mobile/src/features/threads/thread-list-v2-items.tsx (swipe actions, long-press menu)
#   apps/mobile/src/features/threads/threadListV2.ts (drag between sections)
#   apps/mobile/src/state/thread-order.ts, apps/mobile/src/features/threads/threadOrder.ts (drop labels, arrangement held until confirmed)
#   apps/mobile/src/features/threads/CustomSnoozeSheet.shared.tsx, customSnoozeDate.ts (custom snooze choice)
#   apps/mobile/src/features/home/ (dismissal restore on failure, archive blocked while running)
#   apps/mobile/src/features/archive/ArchivedThreadsScreen.tsx (Archived thread options)
#   docs/internals/mobile-navigation.md (back gesture over horizontal scroll)
#   apps/mobile/app.config.ts (Android predictive back)
#   apps/mobile/plugins/withAndroidPredictiveBackCompat
#   apps/mobile/src/lib/copyTextWithHaptic.ts, apps/mobile/src/components/CopyTextButton.tsx (copy feedback)
#   apps/mobile/src/components/ControlPillMenu.android.tsx (long press opens a menu with feedback, tap keeps working)
#   https://github.com/pingdotgg/t3code/pull/23499
#   https://github.com/pingdotgg/t3code/pull/26578
# The thread actions themselves are specified in features/threads/ (settle.feature,
# snooze.feature, pinning-and-order.feature). This file covers how a phone user reaches them.

Feature: Touch gestures on a phone
  Swipes and long presses reach the thread actions without opening the thread. Every swipe
  has a way back, and a swipe that fails on the environment puts the row back.

  Background:
    Given the phone is paired with an environment that supports settling threads

  @mobile @priority-high
  Scenario Outline: Swiping a thread offers the action that fits its state
    Given a thread is <state>
    When the user swipes the thread to reveal its actions
    Then the main action offered is "<primary>"
    And the user is also offered to snooze it

    Examples:
      | state    | primary   |
      | active   | Settle    |
      | settled  | Un-settle |
      | snoozed  | Wake      |

  @mobile @priority-high
  Scenario: A full swipe commits the main action
    Given a thread is active
    When the user swipes the thread all the way across
    Then the thread is settled

  @mobile @priority-high
  Scenario: A full swipe on a settled thread un-settles it
    Given a thread is settled
    When the user swipes the thread all the way across
    Then the thread is active again

  @mobile @priority-high
  Scenario: A full swipe on a snoozed thread wakes it
    Given a thread is snoozed until tomorrow
    When the user swipes the thread all the way across
    Then the thread is no longer snoozed

  @mobile
  Scenario: An environment without settling offers archive instead
    Given the environment predates settling threads
    When the user swipes an active thread to reveal its actions
    Then the main action offered is "Archive"

  # Upstream #21401: the row menu offers Archive on every environment, settling or not.
  @mobile @priority-high
  Scenario: Every thread's menu offers Archive
    Given the environment can settle threads
    When the user opens the menu of an active thread
    Then "Archive" is offered
    When the user chooses "Archive"
    Then the thread is archived

  @mobile
  Scenario Outline: Snoozing by swipe offers preset times
    Given a thread is active
    When the user swipes the thread and chooses to snooze it until <preset>
    Then the thread is snoozed until <preset>

    Examples:
      | preset       |
      | in 1 hour    |
      | in 3 hours   |
      | this evening |
      | tomorrow     |
      | next week    |

  @backlog @mobile @priority-low
  Scenario: Snoozing by swipe accepts a custom date and time
    Given a thread is active
    When the user swipes the thread and snoozes it until a custom date and time
    Then the thread is snoozed until that date and time

  @backlog @mobile @priority-low
  Scenario: The custom snooze choice starts an hour ahead or at two hours
    Given a thread is active
    When the user opens the custom snooze choice
    Then the date and time start one hour from now
    When the user switches to a duration
    Then the duration starts at 2 hours

  # Upstream #38663: with the app in French on an English phone, the chosen day read "May 5".
  @backlog @mobile @priority-low
  Scenario Outline: The custom snooze choice writes its date in the app's language
    Given the phone is in <phone> and the app's language is <app>
    When the user picks the 5th of May in the custom snooze choice
    Then the chosen date reads "<date>"
    And its time follows the phone's 12 or 24-hour clock

    Examples:
      | phone           | app            | date  |
      | US English      | Français       | 5 mai |
      | British English | System default | 5 May |

  @backlog @mobile @priority-low
  Scenario Outline: A custom snooze duration is read the way the user types it
    Given a thread is active
    When the user snoozes it for a custom duration of "<typed>" <unit>
    Then <outcome>

    Examples:
      | typed | unit    | outcome                                                    |
      | 1,5   | hours   | the thread is snoozed for 90 minutes                       |
      | 1.5   | hours   | the thread is snoozed for 90 minutes                       |
      | 0     | hours   | the user is told to enter a positive duration              |
      | soon  | days    | the user is told to enter a positive duration              |

  @backlog @mobile @priority-low
  Scenario: A custom snooze date in the past is refused with a reason
    Given a thread is active
    When the user chooses a custom date and time that has already passed
    Then the thread is not snoozed
    And the user is told to choose a date and time in the future

  @mobile
  Scenario: Backing out of the snooze choice leaves the thread alone
    Given a thread is active
    When the user swipes the thread to snooze it but dismisses the choice
    Then the thread is still active

  @mobile
  Scenario: A swiped row that the environment rejects comes back
    Given the environment will reject settling the thread
    When the user swipes the thread all the way across
    Then the thread returns to its place in the list
    And the user is told the action failed

  # Upstream #37554: the gap of a settled row stayed open until the environment had confirmed it.
  @backlog @mobile @priority-low
  Scenario: The list closes up behind a settled thread without waiting for the environment
    Given the environment is slow to confirm
    When the user swipes a thread all the way across to settle it
    Then the threads below move up as soon as the row has slid away
    And if settling fails the row opens again where it was

  @mobile @priority-high
  Scenario: Archiving is refused while the agent is working
    Given the environment predates settling threads
    And a thread has a turn running
    When the user tries to archive the thread
    Then the thread is not archived
    And the user is told to wait for the agent or stop it first

  @mobile @priority-high
  Scenario: Swipes do not trigger while the list is scrolling
    Given the user is scrolling the thread list
    When the user's finger moves sideways over a thread
    Then no thread action is revealed

  @backlog @mobile @priority-low
  Scenario: A two-finger trackpad swipe reveals thread actions on a tablet
    Given the user has a trackpad attached to a tablet
    When the user swipes sideways with two fingers over a thread
    Then the thread's actions are revealed

  @mobile @priority-high
  Scenario Outline: Long pressing a thread offers its actions
    Given a thread is <state>
    When the user long presses the thread
    Then the user is offered to "<action>"

    Examples:
      | state   | action                     |
      | active  | Settle                     |
      | active  | Snooze                     |
      | active  | Pin                        |
      | pinned  | Unpin                      |
      | active  | Rename                     |
      | active  | Regenerate title           |
      | active  | Copy thread ID             |
      | active  | New thread on branch       |
      | active  | Delete                     |
      | settled | Un-settle                  |
      | snoozed | Wake thread                |

    @backlog
    Examples: Actions the phone does not have yet
      | state   | action                     |
      | active  | Arrange threads            |

  @mobile @priority-high
  Scenario: Deleting from the long-press menu asks first
    When the user chooses to delete a thread from its long-press menu
    Then the user is asked to confirm
    When the user cancels
    Then the thread is still listed

  @backlog @mobile @priority-low
  Scenario: Regenerating a title shows progress until the new title lands
    When the user asks to regenerate a thread's title
    Then the thread shows that its title is regenerating
    And the new title replaces the old one when it arrives

  @backlog @mobile @priority-low
  Scenario Outline: Dragging a thread between sections changes its state
    Given a thread is <from>
    When the user drags the thread into the <to> section
    Then the thread is <result>

    Examples:
      | from    | to      | result              |
      | active  | settled | settled             |
      | pinned  | active  | unpinned            |
      | settled | active  | active again        |
      | snoozed | active  | no longer snoozed   |

  @backlog @mobile @priority-low
  Scenario: Dragging within a section reorders threads
    Given two pinned threads "A" then "B"
    When the user drags "B" above "A"
    Then the pinned threads are ordered "B" then "A"

  @backlog @mobile @priority-low
  Scenario Outline: A dragged thread says what dropping it will do
    Given a thread is <from>
    When the user drags the thread over the <to> section
    Then the drop is labelled "<label>"

    Examples:
      | from    | to      | label    |
      | active  | pinned  | Pin      |
      | pinned  | active  | Unpin    |
      | active  | settled | Settle   |
      | settled | active  | Unsettle |
      | snoozed | active  | Unsnooze |
      | pinned  | pinned  | Reorder  |

  @backlog @mobile @priority-low
  Scenario: A thread cannot be dropped on the snoozed section
    Given a thread is active
    When the user drags the thread over the snoozed section
    Then dropping it there does nothing

  @backlog @mobile @priority-low
  Scenario: A rearranged list keeps its new order until the environment confirms it
    Given two active threads "A" then "B"
    When the user drags "B" above "A"
    Then the list shows "B" then "A" at once
    And the list does not flicker back to "A" then "B" while the environment is still saving the order

  @backlog @mobile @priority-low
  Scenario: Threads cannot be moved again while an arrangement is being saved
    Given the user dragged "B" above "A" and the environment has not confirmed it
    Then no thread offers to move up or down
    When the environment confirms the new order
    Then the threads offer to move up or down again

  # Upstream #25809: a snooze that woke while no thread list was open left moves turned off.
  @backlog @mobile @priority-low
  Scenario: A snooze waking during a move turns moving back on with no thread list open
    Given the user dragged "B" above "A" and the environment has not confirmed it
    And the user left the thread list
    When a snooze wakes and changes the threads' sections
    Then the threads offer to move up or down again once the user returns to the list

  # Upstream #25809
  @backlog @mobile @priority-low
  Scenario: Two snoozes waking in the same minute each wake on time
    Given "A" is snoozed until 10:00:10 and "B" until 10:00:40
    When the thread list is open at 10:00:50
    Then "A" and "B" are both back among the active threads

  @backlog @mobile @priority-low
  Scenario: An arrangement is let go when the list changes underneath it
    Given the user dragged "B" above "A" and the environment has not confirmed it
    When another device pins "C" before the environment confirms
    Then the list shows the environment's order

  # Upstream #23499: at a large text size long titles were cut to one line while arranging.
  @backlog @mobile @priority-low
  Scenario: Arranging threads at a large text size shows two-line titles whole
    Given the user set a large text size and a thread has a title that takes two lines
    When the user arranges the threads
    Then the thread's row and the dragged copy of it show both lines of its title
    And an arrangement under way is let go if the text size changes

  @mobile @priority-high
  Scenario: Long pressing an archived thread offers to unarchive or delete it
    Given the user is looking at archived threads
    When the user long presses an archived thread
    Then the user is offered to unarchive it
    And the user is offered to delete it

  @mobile @priority-high
  Scenario: Swiping from the edge goes back to the previous screen
    Given the user opened a thread from the home screen
    When the user swipes from the leading edge of the screen
    Then the home screen shows

  # Android hands Back to the app, never as a key, and leaves the app when nothing in it takes it.
  @mobile @priority-high
  Scenario Outline: Back closes a thread's menu before it leaves the screen under it
    Given a thread is shown in <screen>
    When the user long presses a thread there
    And the user presses the phone's Back
    Then the thread's menu is gone and the screen under it is as it was
    When the user presses the phone's Back again
    Then <next>

    Examples:
      | screen               | next                       |
      | the thread list      | the phone leaves the app   |
      | the archived threads | the list of settings shows |

  # A dialog of the shell's own has no Back of its own, and holds the window's
  # keys while it is up, as its scrim says: Android gives the app the Back, and
  # nothing steps back under it.
  @mobile @priority-high
  Scenario: Back over a dialog with no back of its own stays on the thread
    Given the user opened a thread from the home screen
    And the user is renaming it in a dialog over the thread
    When the user presses the phone's Back
    Then the app is still in front and the same thread is still the screen under it

  @backlog @mobile
  Scenario: A thread chosen while the back swipe is still finishing opens
    Given the user is swiping back from a thread to the home screen
    When the user taps another thread before the swipe has finished
    Then the tapped thread opens once the home screen has settled

  @backlog @mobile
  Scenario: Tapping a thread again while it opens does not open it twice
    Given the user taps a thread on the home screen
    When the user taps the same thread again before it has opened
    Then one thread screen is open
    And going back returns to the home screen

  @backlog @mobile @priority-low
  Scenario: The back swipe wins over a sideways-scrolling code block
    Given the user is reading a thread with a wide code block scrolled to its start
    When the user swipes from the leading edge over the code block
    Then the user goes back instead of scrolling the code block

  @backlog @mobile @priority-low
  Scenario: A back swipe that starts on a row does not also press the row
    Given the user opened Settings and the environment row is under their finger
    When the user swipes back starting on that row, or starts the swipe and cancels it
    Then the environment's details do not open
    And a plain tap on the row afterwards opens them

  @backlog @mobile @priority-low
  Scenario: A code block scrolled away from its start still scrolls first
    Given the user is reading a thread with a wide code block scrolled to the middle
    When the user swipes toward the start over the code block
    Then the code block scrolls toward its start

  @backlog @mobile @priority-low
  Scenario: Android predictive back previews the screen it returns to
    Given the user is on an Android phone with predictive back
    And the user opened a thread from the home screen
    When the user starts the system back gesture
    Then the home screen is previewed behind the thread
    When the user releases the gesture without completing it
    Then the thread stays open

  @backlog @mobile @priority-low
  Scenario: A snooze time that passed while the choice was open is refused
    Given the user opened the snooze choices for a thread an hour ago
    When the user picks a snooze time that has already passed
    Then the thread is not snoozed
    And the user is told to choose another time

  @mobile
  Scenario: An environment without settling offers archive in the long-press menu
    Given the environment predates settling threads
    When the user long presses an active thread
    Then the user is offered to "Archive"
    And the user is not offered to "Settle" or "Snooze"

  @mobile
  Scenario Outline: The long-press menu of a settled thread leaves out the moves that do not apply
    Given a thread is <state>
    When the user long presses the thread
    Then the user is not offered to "Move up" or "Move down"

    Examples:
      | state   |
      | settled |
      | snoozed |

  @backlog @mobile
  Scenario Outline: Long pressing an unsent task offers to remove it
    Given the list holds <task>
    When the user long presses it
    Then the user is offered to "<action>"

    Examples:
      | task                                              | action  |
      | a task waiting to be sent when the phone reconnects | Delete  |
      | a task that was written but not started           | Discard |

  # Upstream #23205: drafts and unsent tasks had no swipe action.
  @backlog @mobile @priority-low
  Scenario Outline: Swiping a draft or an unsent task offers to remove it
    Given the list holds <row>
    When the user swipes it all the way across
    Then the user is asked to confirm "<action>"
    And once confirmed the row slides out of the list

    Examples:
      | row                                                 | action  |
      | a task that was written but not started             | Discard |
      | a task waiting to be sent when the phone reconnects | Delete  |

  @backlog @mobile
  Scenario: A custom snooze choice is never applied to a different thread
    Given the user opened the custom snooze choice for "Fix cart"
    When "Fix cart" is deleted on another device and the list refreshes
    Then the custom snooze choice closes
    And no other thread is snoozed

  @backlog @mobile @priority-low
  Scenario: Pulling down archived threads refreshes them
    Given the user is looking at archived threads
    When the user pulls down on the list
    Then the phone asks the environments for fresh archived threads

  @backlog @mobile @priority-low
  Scenario: Copying text gives a light tap
    When the user copies text from the app
    Then the text is on the clipboard
    And the phone gives a light physical tap

  @backlog @mobile @priority-low
  Scenario: A phone that cannot give a tap still copies
    Given the phone cannot give physical feedback
    When the user copies text from the app
    Then the text is on the clipboard

  @backlog @mobile @priority-low
  Scenario: A copy the phone refuses is reported and not confirmed
    Given the phone refuses to write to the clipboard
    When the user copies text from the app
    Then the user is told "Could not copy" and to try again
    And the copy control does not show that it copied

  @backlog @mobile @priority-low
  Scenario: The copy control confirms for a moment
    When the user copies text from the app with the copy control
    Then the control shows that it copied
    And a moment later it offers to copy again

  @backlog @mobile @priority-low
  Scenario: A long press that opens a menu is felt and still lets the tap work
    Given the user is on an Android phone
    When the user long presses a control that offers a menu
    Then the phone gives a medium tap of feedback and the menu opens
    When the user taps the same control
    Then the control does what a tap does and no menu opens

  # Upstream #26578: an un-settle while the settle still waited on the MC did nothing at all.
  @backlog @mobile
  Scenario: Un-settling a thread whose settle is still pending is not ignored
    Given the user settled a thread and the MC has not answered yet
    When the user un-settles the thread
    Then the thread is active once the MC answers

  # Upstream #33852: retain inline image zoom on iOS.
  @backlog @mobile @priority-low
  Scenario: An inline image stays zoomed where the user pinched
    When the user pinches to enlarge part of a chat image on iOS and lets go
    Then that part remains enlarged in the conversation
    And zooming back to fit lets the user scroll the conversation again

  # Upstream #37011: diagonal thread-row swipes open on Android instead of scrolling the list.
  @mobile @priority-high
  Scenario: A diagonal swipe opens thread actions on Android
    Given the Android thread list is at rest
    When the user swipes a thread sideways with some upward drift
    Then its actions open without scrolling the list
