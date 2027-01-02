# Sources:
#   https://github.com/pingdotgg/t3code/pull/38176
#   https://github.com/pingdotgg/t3code/pull/29496
#   https://github.com/pingdotgg/t3code/pull/26923
#   https://github.com/pingdotgg/t3code/pull/27894
#   https://github.com/pingdotgg/t3code/pull/24985
#   https://github.com/pingdotgg/t3code/pull/28825
#   https://github.com/pingdotgg/t3code/pull/21071
#   https://github.com/pingdotgg/t3code/pull/18574
#   https://github.com/pingdotgg/t3code/pull/15083
#   https://github.com/pingdotgg/t3code/pull/12648 (folded phone and unfolded split; Android foldables here)
#   https://github.com/pingdotgg/t3code/pull/19988
#   https://github.com/pingdotgg/t3code/pull/20403
#   https://github.com/pingdotgg/t3code/pull/18157
#   https://github.com/pingdotgg/t3code/pull/13085
#   https://github.com/pingdotgg/t3code/pull/13310
#   https://github.com/pingdotgg/t3code/pull/24298
#   https://github.com/pingdotgg/t3code/pull/27086
#   https://github.com/pingdotgg/t3code/pull/27088
#   https://github.com/pingdotgg/t3code/pull/27090
#   https://github.com/pingdotgg/t3code/pull/27205
#   https://github.com/pingdotgg/t3code/pull/27218
#   https://github.com/pingdotgg/t3code/pull/27229
#   https://github.com/pingdotgg/t3code/pull/31251
#   https://github.com/pingdotgg/t3code/pull/31665
#   apps/mobile/src/lib/layout.ts (split view thresholds, pane widths)
#   apps/mobile/src/features/layout/ (sidebar, inspector pane, maximize content)
#   apps/mobile/src/lib/useHoverGesture.ts, components/RowPressable.tsx (hover highlight for mouse and stylus)
#   apps/mobile/src/features/threads/useThreadHeaderOptions.tsx (new task from the thread's header in a split layout)
#   apps/mobile/src/features/keyboard/ (hardware keyboard commands, iPad command palette)
#   apps/mobile/app.config.ts (supportsTablet)
#   apps/mobile/plugins/withAndroidTabletOrientation
#   apps/mobile/modules/hal-c2-composer-editor/ios/HalC2ComposerEditorView.swift (send keys named in the Cmd-hold list)
#   packages/qml/HalC2/Mobile/MobileShell.qml (the desktop's layout from 736 by 480, the phone's below)
#   apps/desktop-qt/src/native/LayoutController.cpp (sidebarMode: the slim rows and rail a window without modes never gets)
#   docs/internals/mobile.md (one root, two layouts)
#   apps/mobile/src/lib/adaptive-navigation.ts, layout.ts (thread and file selection beside the list, sidebar and inspector widths, reading width)
#   https://github.com/pingdotgg/t3code/pull/33213
# Keybinding ids and the desktop command palette are specified in features/navigation/.
# This file covers the tablet layout and hardware keyboards attached to phones and tablets.
#   https://github.com/pingdotgg/t3code/pull/36175

@priority-low
Feature: Tablet layout and hardware keyboards
  On a wide enough screen the app shows the thread list, the thread and an inspector side
  by side. A hardware keyboard reaches the common actions without touching the screen.

  # Side by side is the desktop's layout, which needs 736 by 480: its thread list beside its
  # thread. The React Native app split from 720 by 600.
  @mobile
  Scenario Outline: The layout splits only when the screen is large enough
    Given the app window is <width> wide and <height> tall
    Then the thread list and the thread are shown <arrangement>

    Examples:
      | width | height | arrangement     |
      | 1024  | 768    | side by side    |
      | 736   | 480    | side by side    |
      | 720   | 600    | one at a time   |
      | 844   | 390    | one at a time   |
      | 390   | 844    | one at a time   |

  # Upstream #27088: windows between 600 and 720 points wide got the phone's one-at-a-time stack.
  @backlog @mobile
  Scenario: A window too narrow to split floats the thread list over the page
    Given the app window is 700 wide and 600 tall
    And the user is reading "Fix checkout"
    When the user shows the thread list
    Then it floats over the thread above a dimmed backdrop
    When the user taps the backdrop, presses Back or chooses a thread in it
    Then the thread list closes
    And Back closes a sheet open over the thread list before it closes the list

  # The desktop's slim rows and its rail are for windows narrower than a tablet's: wherever the
  # tablet splits, its thread list keeps its full rows.
  @mobile
  Scenario Outline: A split tablet keeps the full thread list
    Given the app window is <width> wide and <height> tall
    Then the thread list shows its full rows

    Examples:
      | width | height |
      | 736   | 480    |
      | 1024  | 768    |

  # Android foldables with a vertical hinge. The split snaps at 170° and lets go at
  # 175°, because Pixel foldables report the hinge in 5° steps and read 175° nearly flat.
  @backlog @mobile
  Scenario Outline: A foldable bent like a book splits at the crease
    Given the layout is split on a foldable with a vertical hinge
    When the hinge is bent from <from>° to <to>°
    Then the thread list <result>

    Examples:
      | from | to  | result                                  |
      | 180  | 175 | keeps its usual width                   |
      | 175  | 170 | ends at the crease                      |
      | 170  | 175 | goes back to its usual width            |

  @backlog @mobile
  Scenario: A crease that would leave a pane too narrow keeps the usual split
    Given the layout is split on a foldable bent like a book
    And ending the thread list at the crease would leave the list under 280 or the thread under 320 wide
    Then the thread list keeps its usual width

  @backlog @mobile
  Scenario: A menu does not open across the crease
    Given the layout is split on a foldable bent like a book
    When the user opens the thread filter menu
    Then the menu opens on its button's side of the crease

  @backlog @mobile
  Scenario: A foldable opened before the app was ready still follows its crease
    Given the app's window was not ready when it began watching the fold
    When the foldable is bent like a book
    Then the thread list ends at the crease

  @backlog @mobile
  Scenario: Bending the hinge again mid-move moves the split on from where it is
    Given the split is moving to the crease
    When the hinge changes again before it gets there
    Then the edge moves on from where it is without jumping

  # Upstream #18574: folding the phone keeps the composer on the folded screen.
  @backlog @mobile
  Scenario: Folding the phone with a thread open keeps the composer on screen
    Given a thread is open on an unfolded phone
    When the user folds the phone
    Then the thread stays open
    And the whole composer, including Send, is on the folded screen

  # Upstream #31251: on iPad the composer stayed lifted at the docked keyboard's height after the
  # keyboard floated or was minimised, leaving an empty band under it.
  @backlog @mobile @priority-low
  Scenario Outline: The composer follows the keyboard down when it <change>
    Given the user is typing in a thread on a tablet with the docked keyboard
    When the keyboard <change>
    Then the composer sits just above what is left of the keyboard
    And no empty band is left under it

    Examples:
      | change       |
      | floats       |
      | is minimised |

  # The desktop's layout has no empty detail pane: with no thread it lands on a new thread's draft.
  @backlog @mobile
  Scenario: An empty detail pane tells the user what to do
    Given the layout is split
    And no thread is selected
    Then the user is told to choose a thread from the sidebar or start a new task

  # Upstream #24298: Settings on a wide Android screen was one wide page.
  @backlog @mobile
  Scenario: Settings on a wide screen keeps its sections beside the chosen page
    Given the layout is split on an Android tablet or an unfolded phone
    When the user opens Settings
    Then the settings sections are listed beside the Environments page
    When the user chooses another section and opens one of its pages
    Then the sections stay beside it
    And on a narrow screen Settings opens one page at a time, with Back

  @mobile
  Scenario: The user hides and shows the thread sidebar
    Given the layout is split
    When the user maximizes the content
    Then the thread sidebar is hidden
    When the user shows the thread sidebar
    Then the thread sidebar is shown

  # Upstream #27086: some pages beside the sidebar, such as Settings pages and new task, had no sidebar toggle.
  @backlog @mobile @priority-low
  Scenario Outline: Every page beside a movable sidebar offers the sidebar toggle in its bar
    Given the layout is split
    When the user opens <page>
    Then its bar offers to hide and show the thread sidebar

    Examples:
      | page                    |
      | a thread                |
      | a Settings page         |
      | the archived threads    |
      | the thread's files      |
      | a new task              |

  # Upstream #21071: one control switches the split sidebar between threads and pull
  # requests, in place of the rail.
  @backlog @mobile
  Scenario: The split sidebar switches between threads and pull requests
    Given the layout is split
    When the user switches the sidebar to pull requests
    Then the sidebar lists pull requests
    When the user switches the sidebar back
    Then the sidebar lists threads

  # Upstream #27229: with the sidebar hidden, the page switcher stayed behind and covered the composer.
  @backlog @mobile @priority-low
  Scenario: Hiding the split sidebar takes its page switcher with it
    Given the layout is split
    When the thread sidebar is hidden, by the user or to make room for the inspector
    Then the control switching the sidebar's pages is hidden with it
    And nothing covers the composer

  # Upstream #21071: sidebar threads open while Settings or New task is open.
  @mobile
  Scenario Outline: A thread chosen in the split sidebar opens over another screen
    Given the layout is split
    And <screen> is open
    When the user chooses "Add search" in the thread list
    Then "Add search" is shown

    Examples:
      | screen     |
      | a new task |
      | Settings   |

  # The thread list stays beside Settings only while the Settings page keeps its rows whole: at
  # 736 wide, list and Settings sections would leave the page too narrow for its controls.
  @mobile
  Scenario Outline: Settings keeps the split thread list beside it only when there is room
    Given the app window is <width> wide and <height> tall
    And Settings is open
    Then the thread list is <list> beside Settings

    Examples:
      | width | height | list   |
      | 736   | 480    | hidden |
      | 960   | 600    | shown  |

  # Upstream #21071: sidebar taps did nothing until the app had navigated once.
  @backlog @mobile
  Scenario: The split sidebar opens threads straight after launch
    Given the app has just started with the layout split
    When the user chooses "Add search" in the thread list before going anywhere else
    Then "Add search" is shown

  @mobile
  Scenario: The thread's header starts a new task beside the thread
    Given the layout is split
    And the user is reading "Fix checkout"
    When the user chooses to start a new task from the thread's header
    Then the new task opens

  @backlog @mobile
  Scenario: The thread sidebar cannot be hidden on the home screen
    Given the layout is split
    And the user is on the home screen
    Then the thread sidebar is shown
    When the user presses Cmd-\\
    Then the thread sidebar is still shown

  @backlog @mobile
  Scenario: Searching the threads shows a hidden sidebar
    Given the layout is split
    And the user maximized the content so the thread sidebar is hidden
    When the user presses Cmd-F
    Then the thread sidebar is shown
    And the user can search the thread list

  @backlog @mobile
  Scenario: A tablet with no environment connected offers to add one
    Given the layout is split
    And no environment is paired
    Then the detail pane says no environments are connected
    And the user is offered to add an environment

  @mobile
  Scenario: Choosing the thread already shown does nothing
    Given the layout is split
    And the user is reading "Fix checkout"
    When the user chooses "Fix checkout" in the thread list
    Then "Fix checkout" is still shown
    And going back does not stay on "Fix checkout"

  @backlog @mobile
  Scenario: Choosing another thread closes the thread's files pane
    Given the layout is split and the thread's files are shown beside "Fix checkout"
    When the user chooses "Add search" in the thread list
    Then "Add search" is shown
    And the files pane is not shown beside it

  @backlog @mobile
  Scenario: The files pane and the thread's other side pane keep their own widths
    Given the layout is split
    And the user made the thread's files pane wider
    When the thread's other side pane is shown
    Then it has the width it had before the files pane was widened

  # Upstream #24985: on a tablet, opening a subagent or a device took over the thread.
  @backlog @mobile @priority-low
  Scenario Outline: A <item> opens in the inspector beside its thread
    Given the layout is split and the user is in "Fix checkout"
    When the user opens <what>
    Then it opens in the inspector pane with "Fix checkout" still shown
    When the user maximizes it
    Then it fills the screen
    When the user returns from it
    Then it is in the inspector beside "Fix checkout" again

    Examples:
      | item     | what                                     |
      | subagent | a subagent's card in "Fix checkout"      |
      | device   | a device preview from "Fix checkout"     |

  # Upstream #24985
  # Upstream #31665: on a narrow split screen 60% left the thread too little room, and the system
  # dropped the inspector until the app restarted; the widest size now leaves the thread its minimum.
  @backlog @mobile @priority-low
  Scenario: The inspector opens at 40% of the screen and resizes between limits
    Given the layout is split
    When the inspector pane opens for the first time
    Then it takes 40% of the screen's width
    And dragging its divider sizes it between 260 points and 60% of the screen
    And at its widest it still leaves the thread at least 320 points inside the safe area

  @backlog @mobile
  Scenario: A screen reader can widen and narrow the side pane
    Given the layout shows an inspector pane
    And a screen reader is on
    When the screen reader user adjusts the pane's divider up
    Then the pane becomes wider by a small step
    When the screen reader user adjusts the pane's divider down
    Then the pane becomes narrower by a small step
    And the divider tells the screen reader how wide the pane is

  @backlog @mobile
  Scenario: Panes open and close without sliding when the system asks for reduced motion
    Given the user turned on reduced motion
    And the layout is split
    When the user hides and shows the thread sidebar and the inspector
    Then the panes appear and disappear without animating

  # These three need the scenarios' MC to serve a thread's files, which the phone's runner does not yet.
  # The last also needs a decision: the desktop's layout keeps the panel beside the thread at any width.
  @backlog @mobile
  Scenario: The user resizes the inspector pane within limits
    Given the layout shows an inspector pane
    When the user makes the pane wider as far as it goes
    Then the pane stops at its widest size
    When the user makes the pane narrower as far as it goes
    Then the pane stops at its narrowest size

  @backlog @mobile
  Scenario: The files browser sits beside the thread on a large tablet
    Given the app window is 1024 wide
    When the user opens the thread's files
    Then the files browser is shown beside the thread

  # Upstream #27090: a window without room for the inspector opened its files and changes as
  # screens of their own; they are a sheet over the thread instead.
  @backlog @mobile
  Scenario Outline: The thread's inspector is a sheet on a window without room for it
    Given the app window is 760 wide
    When the user opens the thread's <pane>
    Then the <pane> open in a sheet over the thread
    When the user dismisses the sheet or chooses another page
    Then the sheet closes

    Examples:
      | pane    |
      | files   |
      | changes |

  # Upstream #27090: a git action started from the sheet showed its progress behind it.
  @backlog @mobile @priority-low
  Scenario: A git action started from the inspector sheet closes the sheet
    Given the thread's changes are open in a sheet over the thread
    When the user commits from the sheet
    Then the sheet closes so the thread shows the commit's progress

  # Upstream #27205: the inspector panes drew their own bars, and the Git sheet had no way to close it.
  @backlog @mobile
  Scenario Outline: The inspector's bar closes it
    Given the thread's <pane> are shown <where>
    When the user chooses Close in the pane's bar
    Then the <pane> are no longer shown and the thread is

    Examples:
      | pane    | where                 |
      | files   | beside the thread     |
      | files   | in a sheet            |
      | changes | beside the thread     |
      | changes | in a sheet            |

  @mobile
  Scenario: Rotating the tablet keeps the selected thread
    Given the user is reading "Fix checkout" side by side with the list
    When the user rotates the tablet to a narrow window
    Then "Fix checkout" is still shown

  @mobile
  Scenario: Resizing the window keeps the thread and what the user typed
    Given the app window is 1280 wide and 800 tall
    And the user has typed "half a thought"
    When the window narrows to a phone's width
    Then "Tax line" is still shown
    And the composer still reads "half a thought"
    When the window widens again
    Then "Tax line" is shown side by side with the list
    And the composer still reads "half a thought"

  # Upstream #13085: the one-column list and the two-column sidebar share one filter.
  @backlog @mobile
  Scenario: Changing the layout keeps the thread list's project filter and search
    Given the thread list is filtered to the project "Linux" and searched for "Make"
    When the window changes between one column and two columns and back
    Then the thread list is still filtered to "Linux" and searched for "Make"
    When the user clears the project filter and the window changes layout again
    Then the thread list is still unfiltered

  # Upstream #18157. In two columns the empty detail pane offers a new task; with one
  # column there is none, so the list offers it.
  @backlog @mobile
  Scenario: A tablet window too narrow for two columns starts a new task from the thread list
    Given the tablet window is narrow enough to show one column
    When the user starts a new task from the thread list
    Then the user is asked to choose its project

  @mobile
  Scenario: A finger scrolls the thread list beside the thread
    Given the layout is split
    And the thread list is longer than the window
    When the user drags a finger up the thread list
    Then the list scrolls

  @mobile
  Scenario: A mouse arranges the threads a finger scrolls
    Given the layout is split
    And the thread list is longer than the window
    When the user drags the mouse up the thread list
    Then the thread is picked up to be arranged

  @mobile
  Scenario Outline: A thread's menu opens beside the thread for a finger and for a mouse
    Given the layout is split
    When the user <asks> "Tax line" in the list
    Then the thread's menu opens where it was asked for

    Examples:
      | asks              |
      | holds a finger on |
      | right-clicks      |

  @mobile
  Scenario: A mouse resting on a thread offers the thread's actions
    Given the layout is split
    When the user rests the mouse on "Tax line" in the list
    Then the thread's actions are offered on its row

  @mobile
  Scenario: A tablet paired with an empty environment is walked through setting it up
    Given the environment has no projects yet
    When the user pairs a tablet with it
    Then the user is walked through setting it up

  @mobile
  Scenario: A phone paired with an empty environment says where projects are added
    Given the environment has no projects yet
    When the user pairs a phone with it
    Then the user is told projects are added on the environment's machine

  # The root's terminal switch, which mobile-qt's -DHAL_C2_TERMINAL=OFF set; mobile's runner sets it.
  @mobile
  Scenario: A build without the terminal offers none
    Given the app was built without the terminal
    And the layout is split
    Then the thread has no terminal to open
    And the terminal's key does nothing
    And the command palette lists no terminal command

  @mobile
  Scenario: A phone with a keyboard opens the thread's terminal on its own screen
    Given a hardware keyboard is attached to a phone
    And the user is in the thread "Tax line"
    When the user presses the terminal's key
    Then the thread's terminal opens on its own screen

  @mobile
  Scenario: A project action on a phone runs in a terminal
    Given a hardware keyboard is attached to a phone
    And the user is in the thread "Tax line"
    And "shop" has the script "test"
    When the user asks for a project action
    Then "test" runs in a terminal session

  # The Android package lets every device rotate, as Android asks of apps on large screens;
  # nothing holds a phone in portrait.
  @backlog @mobile
  Scenario Outline: Tablets rotate freely while phones stay in portrait
    Given the user is on <device>
    And the system allows auto-rotation
    When the user turns the device to landscape
    Then the app <result>

    Examples:
      | device                  | result                   |
      | an iPad                 | follows the rotation     |
      | an Android tablet       | follows the rotation     |
      | an iPhone               | stays in portrait        |
      | an Android phone        | stays in portrait        |

  # Upstream #28825: an Android tablet held in landscape started in a portrait-width frame with black
  # bars before turning.
  @backlog @mobile @priority-low
  Scenario: An Android tablet held in landscape starts in landscape
    Given the user holds an Android tablet in landscape and the app is not running
    When the user opens the app
    Then it starts in landscape, with no portrait frame first

  @backlog @mobile
  Scenario: Unfolding a foldable unlocks rotation and folding it locks it again
    Given the user is on a folded Android foldable
    When the user unfolds it to tablet size
    Then the app follows the rotation
    When the user folds it again
    Then the app stays in portrait

  # The keys are the desktop's keymap (features/navigation/keybindings.feature), not these: a new
  # thread is Cmd-N and back is Cmd-[, but the sidebar is Cmd-B, the terminal Cmd-J, and the
  # thread's files and review have no key of their own.
  @backlog @mobile
  Scenario Outline: Hardware keyboard commands reach common actions
    Given a hardware keyboard is attached
    And the user is in a thread
    When the user presses <keys>
    Then <outcome>

    Examples:
      | keys        | outcome                                        |
      | Cmd-N       | a new task opens                               |
      | Cmd-F       | the user can search the thread list            |
      | Cmd-[       | the previous screen is shown                   |
      | Cmd-Shift-F | the thread's files open                        |
      | Cmd-Shift-T | the thread's terminal opens                    |
      | Cmd-Shift-R | the thread's review opens                      |
      | Cmd-Shift-C | the pull request link or thread id is copied   |
      | Cmd-\\      | the thread sidebar is toggled                  |

  @mobile
  Scenario: Cmd-K opens the command palette on a tablet
    Given a hardware keyboard is attached to a tablet
    When the user presses Cmd-K
    Then the command palette opens

  @mobile
  Scenario: Cmd-K searches threads on a phone
    Given a hardware keyboard is attached to a phone
    When the user presses Cmd-K
    Then the user can search the thread list

  @mobile
  Scenario: The command palette is driven by arrows and closed with Escape
    Given the command palette is open
    When the user presses Down and then Return
    Then the second entry runs
    When the user opens the palette again and presses Escape
    Then the command palette is closed

  @mobile
  Scenario: Typing a greater-than sign narrows the palette to actions
    Given the command palette is open
    When the user types ">"
    Then only actions are listed

  @mobile
  Scenario Outline: Cmd and a number jump to a thread in list order on a tablet
    Given a hardware keyboard is attached to a tablet
    And the sidebar lists "A", "B" and "C" in that order
    When the user presses Cmd-<n>
    Then "<thread>" is shown

    Examples:
      | n | thread |
      | 1 | A      |
      | 3 | C      |

  @backlog @mobile
  Scenario: Cmd and a number past the end of the list does nothing
    Given a hardware keyboard is attached to a tablet
    And the sidebar lists "A", "B" and "C" in that order
    And "A" is shown
    When the user presses Cmd-7
    Then "A" is still shown

  @backlog @mobile
  Scenario: Cmd and a number follows the list as the user sees it
    Given a hardware keyboard is attached to a tablet
    And the sidebar lists "A", "B" and "C" in that order
    And the user has narrowed the list to "B" and "C"
    When the user presses Cmd-1
    Then "B" is shown

  @backlog @mobile
  Scenario: Cmd and a number counts threads and not the headings between them
    Given a hardware keyboard is attached to a tablet
    And the sidebar lists a heading, then "A", then another heading, then "B"
    When the user presses Cmd-2
    Then "B" is shown

  @backlog @mobile
  Scenario Outline: Thread commands do nothing away from the thread list and a thread
    Given a hardware keyboard is attached
    And the user is on the settings screen
    When the user presses <keys>
    Then the settings screen is still shown

    Examples:
      | keys        |
      | Cmd-1       |
      | Cmd-Shift-F |
      | Cmd-Shift-T |
      | Cmd-Shift-R |
      | Cmd-Shift-C |

  @backlog @mobile
  Scenario Outline: A key for a screen that is already shown does nothing
    Given a hardware keyboard is attached
    And the user is looking at the thread's <screen>
    When the user presses <keys>
    Then the thread's <screen> is still shown
    And no second copy of it is opened

    Examples:
      | screen   | keys        |
      | files    | Cmd-Shift-F |
      | terminal | Cmd-Shift-T |
      | review   | Cmd-Shift-R |

  @backlog @mobile
  Scenario: Back does nothing on the home screen when there is nowhere to go
    Given a hardware keyboard is attached
    And the user is on the home screen and has opened nothing before it
    When the user presses Cmd-[
    Then the home screen is still shown

  @backlog @mobile
  Scenario: Copying a reference says what was copied
    Given a hardware keyboard is attached
    And the user is in a thread with an open pull request
    When the user presses Cmd-Shift-C
    Then the user is told the pull request link was copied and sees the link
    And the confirmation goes away by itself after three seconds

  @backlog @mobile
  Scenario: A reference that could not be copied says to try again
    Given a hardware keyboard is attached
    And the user is in a thread
    And the phone does not let the app write to the clipboard
    When the user presses Cmd-Shift-C
    Then the user is told the reference could not be copied and to try again

  @backlog @mobile
  Scenario: Copying a reference is not offered while the terminal is shown
    Given a hardware keyboard is attached
    And the user is looking at the thread's terminal
    When the user presses Cmd-Shift-C
    Then nothing is copied
    And the terminal receives the key

  @backlog @mobile
  Scenario: Arrow keys in the command palette wrap around at the ends
    Given the command palette is open
    When the user presses Up on the first entry
    Then the last entry is highlighted
    When the user presses Down on the last entry
    Then the first entry is highlighted

  @backlog @mobile
  Scenario: Thread actions are in the command palette only inside a thread
    Given a hardware keyboard is attached to a tablet
    When the user opens the command palette from the home screen
    Then it lists no action for a thread's files, terminal, review or pull request link
    When the user opens a thread and opens the command palette
    Then it lists an action for the thread's files, terminal, review and pull request link or thread id

  # iPadOS draws that list for an app's key commands; there is no iOS build, and Android has no such list.
  @backlog @mobile
  Scenario: Holding Cmd lists the available keyboard commands
    Given a hardware keyboard is attached to an iPad
    When the user holds Cmd
    Then the available keyboard commands are listed

  @backlog @mobile
  Scenario Outline: The keyboard command list names what the send keys will do now
    Given a hardware keyboard is attached to an iPad
    And the agent is working and the follow-up setting is <setting>
    When the user holds Cmd in the composer
    Then the list names the send keys "<entry>"
    And a plain Return and Shift-Return are listed according to the Return key setting

    Examples:
      | setting | entry         |
      | queue   | Queue Message |
      | steer   | Steer Message |

  @backlog @mobile
  Scenario: The command list offers no send keys while the composer cannot send
    Given a hardware keyboard is attached to an iPad
    And the composer is read only or the user is still composing a word
    When the user holds Cmd in the composer
    Then no send or new line keys are listed

  # The phone layout shows one screen at a time and the desktop's has one keymap, so no two screens share a key yet.
  @backlog @mobile
  Scenario: The screen opened last handles a keyboard command both screens use
    Given the user opened a screen over the thread that also handles Cmd-F
    When the user presses Cmd-F
    Then the screen opened last handles it
    And the thread screen does not

  # Upstream #21071: in split view a thread or pull request replaces the detail pane with no slide-in.
  @mobile
  Scenario: Choosing another thread beside the list swaps the thread without stacking screens
    Given the layout is split
    And the user is reading "Fix checkout"
    When the user chooses "Add search" in the thread list
    Then "Add search" takes the place of "Fix checkout" beside the list without sliding in
    When the user goes back
    Then the user does not return to "Fix checkout"

  @backlog @mobile
  Scenario: Choosing a thread from the home screen keeps the home screen under it
    Given the layout is split and the user is on the home screen
    When the user chooses "Fix checkout" in the thread list
    Then "Fix checkout" is shown
    When the user narrows the window until the layout is one at a time
    And the user goes back
    Then the home screen is shown

  @backlog @mobile
  Scenario: Choosing a thread while a sheet is open closes the sheet
    Given the layout is split and a sheet is open over the thread
    When the user chooses another thread in the thread list
    Then the sheet closes
    And the chosen thread is shown beside the list

  @backlog @mobile
  Scenario: Choosing a file beside the thread leaves one step back to the thread
    Given the app window is 1024 wide and the files browser is beside the thread
    When the user chooses "src/cart.ts" and then "src/cart.test.ts"
    Then "src/cart.test.ts" is shown
    When the user goes back
    Then the thread is shown

  # Upstream #27218: with the sidebar stepped aside, the sidebar button closes the inspector and brings it back.
  @backlog @mobile
  Scenario: The sidebar steps aside when the inspector would leave the thread too narrow
    Given the app window is wide enough for the inspector but not for the list, the thread and the inspector together
    When the user shows the inspector
    Then the thread list is hidden
    And the thread and the inspector are shown
    When the user hides the inspector
    Then the thread list is shown again
    When the user shows the inspector and then the thread sidebar
    Then the inspector closes and the thread list and the thread are shown

  # Upstream #21071: on Android the thread, the composer and the full-width thread list stop at 640dp and stay centred.
  @backlog @mobile
  Scenario: Reading text in a thread stays a comfortable width on a wide window
    Given the app window is wider than the thread's reading width
    When the user reads a thread
    Then the thread's text is centred
    And its lines do not stretch across the whole window

  @backlog @mobile
  Scenario Outline: A row under a mouse or stylus is highlighted and one under a finger is not
    When the user rests <pointer> on a row of a list
    Then the row <effect>

    Examples:
      | pointer    | effect                |
      | a mouse    | is highlighted        |
      | a stylus   | is highlighted        |
      | a finger   | is not highlighted    |

  @backlog @mobile
  Scenario: Hovering a row does not get in the way of tapping or scrolling it
    Given a mouse rests on a row of a list
    When the user taps the row
    Then the row opens
    When the user scrolls the list
    Then the list scrolls

  # Upstream #13310: a folded phone's cover screen, after a split thread was left unfolded.
  @backlog @mobile
  Scenario: Returning to the app on a folded phone keeps the composer and Send on screen
    Given the user is writing a draft in a thread on an unfolded phone with the keyboard open
    When the app goes to the background, the phone folds, and the app returns on the cover screen
    Then the composer fits the cover screen and Send is visible
    And the draft text is still there

  # Upstream #15083: on iPadOS 18 a pending task tapped in the split sidebar never opened.
  @backlog @mobile
  Scenario: A pending task chosen in the split thread list opens beside it
    Given the layout is split
    And a pending task is waiting in "shop"
    When the user chooses the pending task in the thread list
    Then the pending task opens for editing beside the list

  # Upstream #33213: the thread bar's generic "Show inspector" toggle read as a second sidebar
  # button; the inspector now opens from what it shows and closes from its own bar.
  @backlog @mobile @priority-low
  Scenario: The thread's bar has no inspector toggle
    Given the layout is split
    When the user opens a thread
    Then its bar offers to hide and show the thread sidebar
    And its bar has no control that only shows or hides the inspector
    When the user opens the thread's files from the thread
    Then the files open in the inspector
    And the inspector's bar closes it
  # Upstream #27894: on iPad, switching the sidebar tab away from Chats and back froze new thread updates.
  @backlog @mobile
  Scenario: The tablet sidebar keeps showing new threads after switching sidebar tabs
    Given the layout is split on a tablet with Chats open in the sidebar
    When the user switches the sidebar to another tab and back to Chats
    And a new thread is created
    Then the new thread appears in the Chats sidebar list

  # Upstream #29496: opening a thread on a touch tablet no longer focuses the composer.
  @backlog @mobile
  Scenario: Reading a thread on a touch tablet leaves the keyboard closed
    When the user opens a thread on a touch tablet in landscape
    Then the on-screen keyboard stays closed until the user chooses to type

  # Upstream #26923: keep the thread column out of the iPhone Duo fold.
  @backlog @mobile @priority-low
  Scenario: A thread stays clear of a wide fold
    Given the phone is bent like a book with a wide crease
    When the user reads a thread with the thread list shown or hidden
    Then the conversation and composer stay entirely on one side of the crease

  # Upstream #36175: opening a sub-agent from its parent thread on a narrow iPad split view
  # dropped the Back button and edge-swipe back gesture, stranding the user in the child thread.
  @backlog @mobile
  Scenario: A sub-agent opened from its parent on a narrow iPad split view keeps Back
    Given the user is viewing a parent thread in a narrow iPad split view
    When the user opens a sub-agent thread from that parent thread
    Then the header shows a Back button and edge-swipe returns to the parent thread

  # Upstream #38176: the last section of the Git panel stayed under Android's navigation bar.
  @backlog @mobile
  Scenario: The end of a side panel clears Android's navigation bar
    Given an Android tablet shows its navigation bar
    When the user scrolls the git panel beside the thread to its end
    Then the whole worktree path can be read above the navigation bar
