# Sources:
#   https://github.com/pingdotgg/t3code/pull/33248
#   https://github.com/pingdotgg/t3code/pull/29628
#   https://github.com/pingdotgg/t3code/pull/28016
#   https://github.com/pingdotgg/t3code/pull/26724
#   https://github.com/pingdotgg/t3code/pull/25901
#   https://github.com/pingdotgg/t3code/pull/25444
#   https://github.com/pingdotgg/t3code/pull/27691
#   https://github.com/pingdotgg/t3code/pull/31924
#   https://github.com/pingdotgg/t3code/pull/26874
#   https://github.com/pingdotgg/t3code/pull/19697
#   https://github.com/pingdotgg/t3code/pull/22607
#   https://github.com/pingdotgg/t3code/pull/21401
#   https://github.com/pingdotgg/t3code/pull/30346
#   https://github.com/pingdotgg/t3code/pull/29602
#   docs/user/thread-sidebar.md (Pinning, Undo, Arranging threads, drag between sections)
#   apps/web/src/components/Sidebar.tsx (pin, unpin, drag and drop, confirm unpin)
#   apps/web/src/components/Sidebar.drag.ts, Sidebar.pointer.ts (drag collisions, a drag that is cancelled)
#   apps/web/src/components/chat/threadContextDrag.ts (dropping threads on the composer)
#   apps/web/src/components/sidebar/SidebarThreadUndoNotice.tsx
#   apps/web/src/hooks/showThreadUndoNotice.ts
#   apps/web/src/hooks/threadUndo.ts
#   apps/web/src/hooks/useThreadActions.ts (the title each failed undo reports)
#   packages/qml/HalC2/Bricks/Sidebar.qml (pinned section, divider)
#   apps/desktop-qt/parity/features.backlog.test.ts (sidebar-multi-select-and-reorder)
#   packages/contracts/src/orchestrationV2.ts (thread.pin, thread.unpin, thread.pin.reorder, thread.active.reorder, thread.pinned, thread.unpinned, thread.pin-reordered, thread.active-reordered)
#   apps/server-ex/lib/hal_c2/orchestration.ex (pin, unpin, pin.reorder, active.reorder)
#   apps/web/src/components/ChatView.tsx (the pin shortcut on the open thread)

Feature: Pinning and arranging threads
  Pinned threads stay at the top of the list. Pinned and active threads can be put in
  any order, and that order is kept by the environment so every device sees it.

  Background:
    Given a connected environment with the active threads "Alpha", "Beta" and "Gamma"

  @desktop
  Scenario: Pinned threads are listed above active threads
    Given "Gamma" is pinned
    When the user looks at the thread list
    Then "Gamma" is listed in the pinned section above "Alpha" and "Beta"

  @desktop @mobile @backlog-mobile @priority-high
  Scenario: Pinning a thread
    When the user pins "Beta"
    Then "Beta" moves to the pinned section
    And every connected device shows "Beta" as pinned

  @desktop @mobile @backlog-mobile @priority-high
  Scenario: Unpinning a thread
    Given "Beta" is pinned
    When the user unpins "Beta"
    Then "Beta" returns to its place among the active threads

  # Upstream #29602: pinning a settled thread never recorded its return, so unpinning it dropped it to
  # where it was created.
  @backlog @mc @desktop @mobile
  Scenario: A settled thread that is pinned and unpinned is listed where it came back
    Given "Delta" was created before "Alpha" and is settled
    When the user pins "Delta" and later unpins it
    Then "Delta" is listed among the active threads as returned when it was pinned
    And it is not listed below "Alpha" at the place it was created

  @desktop @backlog-desktop @mobile @backlog-mobile @priority-high
  Scenario: A pinned thread shows a pin that unpins it
    Given "Beta" is pinned
    Then the row of "Beta" shows a pin labelled "Unpin thread"
    When the user clicks the pin on the row of "Beta"
    Then "Beta" is unpinned, asking first when the user wants confirmation

  @desktop @mobile @backlog-mobile
  Scenario: Unpinning asks first when the user wants confirmation
    Given "Beta" is pinned
    And the user asked to confirm before unpinning
    When the user unpins "Beta"
    Then the user is asked "Unpin thread 'Beta'? This will move the thread out of your pinned section."
    And "Beta" stays pinned until the user confirms

  @backlog @desktop
  Scenario Outline: The pin shortcut pins or unpins the open thread and reports a refusal
    Given the user has "Beta" open and it is <state>
    And the environment refuses the change with "Not now"
    When the user presses the shortcut that pins a thread
    Then the user sees an "error" toast "<message>" saying "Not now"
    And "Beta" is still <state>

    Examples:
      | state      | message                |
      | not pinned | Failed to pin thread   |
      | pinned     | Failed to unpin thread |

  @backlog @desktop
  Scenario: The pin shortcut does nothing where there is nothing to pin
    Given the user is writing the first message of a new thread
    When the user presses the shortcut that pins a thread
    Then nothing is pinned and no error is shown

  # Upstream #21401: the phone offers the same five-second undo after settle, snooze and unpin.
  @desktop @mobile @backlog-mobile @priority-high
  Scenario Outline: Undoing a thread change
    Given the user just <changed> "Beta"
    When the user undoes the change within five seconds
    Then "Beta" is back where it was before

    Examples:
      | changed  |
      | unpinned |
      | settled  |
      | snoozed  |
      | archived |

  # Upstream #21401: undoing a settle does not try to restore a snooze that has run out.
  @backlog @desktop @mobile
  Scenario: Undoing a settle after the thread's snooze ran out restores it without an error
    Given "Beta" was snoozed until 09:00 and it is now 10:00
    And the user just settled "Beta"
    When the user undoes the change
    Then "Beta" is active again
    And the user is not told the snooze could not be restored

  # Upstream #21401: pinning a thread cancels any undo still pending for it.
  @backlog @desktop @mobile @priority-low
  Scenario: Pinning a thread cancels its pending undo
    Given the user just settled "Beta"
    When the user pins "Beta" before the undo times out
    Then there is no undo left for settling "Beta"
    And "Beta" stays pinned

  # Upstream #25444: an Undo from before an archive or delete stayed on offer and then failed or came back.
  @backlog @desktop
  Scenario Outline: Archiving or deleting a thread withdraws its earlier undo
    Given the user just <changed> "Beta"
    When the user <ends> "Beta" before the undo times out
    Then there is no undo left for <changed> "Beta"

    Examples:
      | changed  | ends     |
      | unpinned | deletes  |
      | settled  | archives |
      | snoozed  | archives |
      | archived | deletes  |

  @backlog @desktop @mobile
  Scenario Outline: An undo that fails says so and leaves the thread as it is
    Given the user just <changed> "Beta"
    And the environment refuses the undo
    When the user undoes the change
    Then the user is told "<message>"
    And "Beta" stays <changed>

    Examples:
      | changed  | message                |
      | archived | Failed to undo archive |
      | unpinned | Failed to undo unpin   |
      | settled  | Failed to undo settle  |

  @desktop
  Scenario Outline: The undo offer counts the threads it will restore and names the shortcut
    Given the user just <changed> "Alpha"
    And the user just <changed> "Beta"
    Then one notice reads "<notice>" and names the undo shortcut
    When the user undoes the change
    Then "Alpha" is back where it was before
    And "Beta" is back where it was before

    Examples:
      | changed  | notice             |
      | settled  | Settled 2 threads  |
      | unpinned | Unpinned 2 threads |
  # Upstream #26874: the undo notice covered the bottom thread row for five seconds.
  @backlog @desktop
  Scenario: The undo notice never covers a thread or moves the list
    Given the sidebar is at its narrowest
    When the user settles the bottom thread "Beta"
    Then the undo notice sits in the sidebar footer beside its buttons and reads "Settled, Ctrl+Z to undo"
    And the thread now at the bottom of the list is fully visible and has not moved
    And where the footer has no room for the count, the notice reads "Ctrl+Z to undo" without cutting a word


  @desktop
  Scenario: Undo reopens an archived thread the user was viewing
    Given the user is viewing "Beta"
    And the user just archived "Beta"
    When the user undoes the change
    Then "Beta" is restored and opened again

  # Upstream #22607: typing after the change gives the undo shortcut back to the text.
  @desktop
  Scenario: The undo shortcut only acts when no text is being edited
    Given the user just unpinned "Beta"
    And the user is typing in the composer
    When the user presses the undo shortcut
    Then the text edit is undone
    And "Beta" stays unpinned

  @desktop @mobile @backlog-mobile @priority-low
  Scenario: The undo offer expires
    Given the user just unpinned "Beta"
    When five seconds pass
    Then the change can no longer be undone

  @backlog @desktop @mobile
  Scenario: Pinning or unpinning keeps the list where the user was reading
    Given the user has scrolled down the thread list
    When the user pins "Gamma"
    Then the list stays scrolled to the same place

  @mc
  Scenario: Pinned threads can be reordered
    Given "Alpha" and "Beta" are pinned in that order
    When a client moves "Beta" above "Alpha"
    Then the pinned threads are listed as "Beta", "Alpha"
    And the order survives a refresh

  @mc
  Scenario: Active threads can be reordered
    When a client moves "Gamma" above "Alpha"
    Then the active threads are listed with "Gamma" before "Alpha"
    And every connected device sees the same order

  @mc
  Scenario: Moving one thread does not renumber the others
    Given "Alpha", "Beta" and "Gamma" are pinned in that order
    When a client moves "Gamma" between "Alpha" and "Beta"
    Then only "Gamma" is changed

  @desktop
  Scenario: Moving a thread up or down from its menu
    Given the Working section is off
    When the user moves "Beta" up
    Then "Beta" is listed above "Alpha"

  @desktop
  Scenario: New threads appear above arranged active threads
    Given the user arranged the active threads by hand
    When a new thread "Delta" is created
    Then "Delta" is listed above the arranged threads

  @backlog @desktop @mobile
  Scenario: A thread that is reopened leads the active threads
    Given "Gamma" was settled and the user arranged the active threads by hand
    When the user reopens "Gamma"
    Then "Gamma" is listed above the arranged threads
    And a thread that wakes from the settled section on new activity is listed there too

  @backlog @desktop @mobile
  Scenario: Pinned threads that were never arranged follow the arranged ones, newest first
    Given "Alpha" was pinned before the environment learned to arrange pinned threads
    And "Beta" and "Gamma" were arranged by hand
    When the user looks at the pinned section
    Then "Beta" and "Gamma" are listed in the order the user gave them
    And "Alpha" is listed after them

  @backlog @desktop @mobile @priority-low
  Scenario: Moving a thread beside one that was never arranged arranges the section once
    Given "Alpha" and "Beta" are pinned and were never arranged
    When the user moves "Beta" above "Alpha"
    Then the pinned threads are listed as "Beta", "Alpha"
    And every pinned thread now has a place of its own in the order
    When the user moves "Alpha" above "Beta"
    Then only "Alpha" is changed

  @backlog @desktop @mobile @priority-low
  Scenario: Arranging leaves the places of threads that are filtered out alone
    Given "Gamma" is hidden from the thread list by a filter
    And "Alpha" and "Beta" are pinned in that order
    When the user moves "Beta" above "Alpha"
    Then "Gamma" keeps its place in the order
    And no thread is given the place "Gamma" holds

  @backlog @desktop @mobile
  Scenario: Threads that share a place in the order are listed the same way on every device
    Given "Alpha" on "Laptop" and "Alpha" on "Build box" were given the same place in the order
    When two devices look at the pinned section
    Then both list the threads in the same order

  @backlog @mobile
  Scenario Outline: A thread at either end of the list cannot be moved past it
    Given "Alpha", "Beta" and "Gamma" are pinned in that order
    When the user looks at the arrangement actions of <thread>
    Then nothing is offered that would move <thread> <direction> past the end

    Examples:
      | thread  | direction |
      | "Alpha" | up        |
      | "Gamma" | down      |

  # Upstream #25190: with the Working section on (the default) the active list orders by when
  # threads came back from it instead, and cannot be arranged.
  @desktop @mobile @backlog-mobile @priority-high
  Scenario: Activity does not reorder threads
    Given the Working section is off
    When the agent finishes work in "Gamma"
    Then the order of the active threads does not change

  @desktop @mobile @backlog-mobile
  Scenario: Pinning and snoozing keep an active thread's position for later
    Given "Beta" is the second active thread
    When the user pins and then unpins "Beta"
    Then "Beta" is the second active thread again

  @desktop
  Scenario: Arranging is unavailable on an environment that needs an update
    Given the Working section is off
    And the environment does not support reordering active threads
    When the user tries to move "Beta"
    Then the user is told "Update this environment's server to reorder active threads."

  @desktop
  Scenario Outline: Reordering threads by dragging within a section is kept
    Given the Working section is off
    And the <section> threads are "Alpha" then "Beta"
    When the user drags "Beta" above "Alpha"
    Then the <section> threads are "Beta" then "Alpha"
    And the order is the same after a restart

    Examples:
      | section |
      | pinned  |
      | active  |

  @desktop
  Scenario Outline: Dragging a thread between sections
    Given "Beta" is <from>
    When the user drags "Beta" <onto>
    Then "Beta" is <result>

    Examples:
      | from    | onto                            | result                        |
      | active  | into the pinned section         | pinned at the drop position   |
      | pinned  | into the active section         | unpinned without confirmation |
      | active  | onto the settled section header | settled                       |
      | settled | into the active section         | un-settled                    |
      | snoozed | into the active section         | woken                         |

  # Upstream #30346: the settled drop hint scrolled itself into view on every drag, so a list
  # taller than the sidebar jumped and the drop landed away from the pointer.
  @backlog @desktop @priority-low
  Scenario: Dragging a thread in a long list keeps the list under the pointer
    Given the thread list is taller than the sidebar
    When the user starts dragging "Beta" and holds it still
    Then the list does not scroll
    And "Beta" drops where the pointer is
    But dragging down to the settled section brings its drop hint into view

  @desktop
  Scenario: A thread cannot be dragged into the snoozed shelf
    When the user drags "Beta" onto the snoozed section
    Then nothing happens to "Beta"

  @desktop
  Scenario: Dragging to the top pins when nothing is pinned yet
    Given no thread is pinned
    When the user drags "Gamma" to the top of the list
    Then "Gamma" is pinned

  @desktop
  Scenario: Dropping files onto a thread attaches them
    When the user drops two files onto "Beta" in the thread list
    Then "Beta" opens
    And the files are attached to its composer with the usual attachment limits

  @backlog @desktop @mobile @priority-low
  Scenario: Reordered threads respect reduced motion
    Given the user prefers reduced motion
    When a thread moves in the list
    Then it moves without animation

  @backlog @desktop
  Scenario: Dragging threads out of the list onto the composer attaches them as context
    Given "Alpha" and "Gamma" are selected
    When the user drags "Alpha" out of the list and drops it on the composer
    Then the composer references "Alpha" and "Gamma"
    And the order of the threads in the list is unchanged

  @backlog @desktop
  Scenario Outline: A thread is dragged onto the composer from <where>
    Given <where> shows "Alpha"
    When the user drags "Alpha" onto the composer
    Then the composer references "Alpha"

    # Upstream #28016: rows in the sidebar's search results could not be dragged at all.
    Examples: search results
      | where                            |
      | the thread list's search results |

    # Upstream #26724: with the list grouped by project, its rows could not be dragged at all.
    Examples: grouped by project
      | where                              |
      | the thread list grouped by project |

  # Upstream #31924: leaving the list on the way to the composer crossed its bottom edge, and
  # the list scrolled away, often to the end.
  @backlog @desktop @priority-low
  Scenario: Dragging a thread onto the composer leaves the list where it was scrolled
    Given the thread list is scrolled to the top and "Gamma" is near its bottom
    When the user drags "Gamma" out of the list, over its bottom edge, and drops it on the composer
    Then the composer references "Gamma"
    And the thread list is still scrolled to the top

  # Upstream #27691: picking up a thread near the bottom ran the list to its end with the
  # pointer held still; only a drag held at the edge scrolls now, and steadily.
  @backlog @desktop @priority-low
  Scenario: Picking up a thread near the bottom of a long list does not scroll it
    Given the thread list holds 500 threads and "Gamma" is near the bottom of what is shown
    When the user picks up "Gamma", moves it a few pixels and holds it still
    Then the list does not scroll
    But holding "Gamma" at the list's bottom edge scrolls the list steadily toward its end

  @backlog @desktop
  Scenario: Dropping a dragged thread outside the list and outside the composer does nothing
    When the user drags "Beta" out of the list and drops it somewhere that is not the composer
    Then "Beta" stays where it was
    And no thread changes section

  @backlog @desktop @priority-low
  Scenario Outline: A drag that is interrupted changes nothing
    When the user starts dragging "Beta" and <interruption>
    Then "Beta" stays where it was

    Examples:
      | interruption                  |
      | presses Escape                |
      | the window loses focus        |
      | the window is resized         |
      | releases the button elsewhere |

  @backlog @desktop
  Scenario: Letting go of a dragged thread does not open it
    When the user drags "Beta" to a new place and lets go
    Then "Beta" is not opened by the release

  @backlog @desktop
  Scenario Outline: A drag the environment refuses puts the thread back and says so
    Given the environment refuses the change
    When the user drags "Beta" <where>
    Then "Beta" returns to where it was
    And the user is told "<told>"

    Examples:
      | where                                | told                              |
      | onto the settled section header      | Failed to settle thread           |
      | into the active section from settled | Failed to un-settle thread        |
      | into the active section from snoozed | Failed to wake thread             |
      | to a new place among active threads  | Failed to reorder active threads  |
      | to a new place among pinned threads  | Failed to reorder pinned threads  |

  # Upstream #25901: screen reader users got no announcement when pinning a thread or undoing a thread action.
  @backlog @desktop @priority-low
  Scenario: Screen readers announce pinning a thread and undoing a thread action
    Given a screen reader is running
    When the user pins a thread
    Then the screen reader announces "Pinned 1 thread"
    When the user undoes a thread action
    Then the screen reader announces what was restored once the undo finishes

  # Upstream #33248: undoing a settle puts the thread back where you placed it.
  @backlog @shared @priority-high
  Scenario: Undoing a settle restores the manual Active order
    Given the user placed "Alpha" between "Beta" and "Gamma" in Active
    When the user settles "Alpha" and undoes the settle
    Then "Alpha" is back between "Beta" and "Gamma"

  # Upstream #29628: on mobile, archiving or deleting a thread cleared its earlier Settled,
  # Snoozed or Unpinned Undo before the server accepted the request, losing Undo if it failed.
  @backlog @mobile
  Scenario: A failed archive or delete on mobile keeps an earlier Settled, Snoozed or Unpinned Undo
    Given the user recently settled, snoozed or unpinned a thread on mobile and its Undo toast is active
    When the user archives or deletes that thread and the server rejects the request
    Then the earlier Undo remains available until an archive or delete actually succeeds
