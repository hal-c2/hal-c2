# Sources:
#   https://github.com/pingdotgg/t3code/pull/37727
#   https://github.com/pingdotgg/t3code/pull/38731
#   https://github.com/pingdotgg/t3code/pull/31710
#   https://github.com/pingdotgg/t3code/pull/33192
#   https://github.com/pingdotgg/t3code/pull/18850
#   https://github.com/pingdotgg/t3code/pull/14786
#   https://github.com/pingdotgg/t3code/pull/14595
#   https://github.com/pingdotgg/t3code/pull/13344
#   https://github.com/pingdotgg/t3code/pull/11580
#   https://github.com/pingdotgg/t3code/pull/23752
#   https://github.com/pingdotgg/t3code/pull/23839
#   https://github.com/pingdotgg/t3code/pull/23676
#   https://github.com/pingdotgg/t3code/pull/23780
#   https://github.com/pingdotgg/t3code/pull/25877
#   https://github.com/pingdotgg/t3code/pull/26690
#   https://github.com/pingdotgg/t3code/pull/32569
#   docs/user/keyboard-focus.md
#   packages/qml/HalC2/Bricks/Sidebar.qml (list keyboard navigation)
#   packages/qml/HalC2/Bricks/SettingsNav.qml
#   packages/qml/HalC2/Bricks/RightPanel.qml (tab activation from the keyboard)
#   packages/qml/HalC2/Bricks/Composer.qml (focusInput)
#   packages/qml/HalC2/Bricks/TerminalDrawer.qml (focusTerminal, focus on open)
#   apps/desktop-qt/tests/native/tst_ShellExamples.cpp (terminalDrawerTakesAndReturnsTheKeyboard,
#     panelTabsSupportKeyboardActivationAndClose)
#   apps/desktop-qt/tests/tst_SettingsNav.qml
#   apps/desktop-qt/src/native/NavigationController.cpp (leaving settings)
#   packages/qml/HalC2/Bricks/WindowControls.qml (accessible names)
#   packages/qml/HalC2/Bricks/Timeline.qml, CommandPalette.qml (accessible names)
#   apps/desktop-qt/src/native/CommandPaletteController.cpp (a background update keeps the query and highlight)
#   apps/web/src/components/ChatView.tsx (typing and pasting with nothing focused, focus on returning
#     to the window, page keys from the composer)
#   https://github.com/pingdotgg/t3code/pull/29179
#   https://github.com/pingdotgg/t3code/pull/26692

Feature: Keyboard focus and keyboard-only use
  Everything a user can do with the pointer can be done from the keyboard, and focus lands
  where the user expects after each action.

  Rule: Where focus goes

    @desktop
    Scenario: The palette keeps focus while it is open
      Given the command palette is open
      When a background update changes the thread list
      Then the command palette search still has keyboard focus

    # Upstream #18850: with no composer on screen, dismissing the palette returns focus to
    # what had it before; with a composer, focus goes to the composer as before.
    @backlog @desktop
    Scenario: Dismissing the palette away from a thread returns focus to where it was
      Given the settings search has keyboard focus
      When the user opens the command palette and dismisses it with Escape
      Then the settings search has keyboard focus again

    @desktop
    Scenario Outline: Thread shortcuts do nothing while the command palette is open
      Given the command palette is open
      When the user presses <key>
      Then "<command>" does not run
      And the command palette is open

      Examples:
        | key         | command             |
        | mod+shift+m | modelPicker.toggle  |
        | mod+d       | diff.toggle         |
        | mod+o       | editor.openFavorite |
        | mod+alt+b   | rightPanel.toggle   |

    # The palette's own modes and what belongs to the window, not the thread.
    @desktop
    Scenario Outline: The window's shortcuts still run while the command palette is open
      Given the command palette is open
      When the user presses <key>
      Then "<command>" runs

      Examples:
        | key   | command           |
        | mod+b | sidebar.toggle    |
        | mod+p | filePicker.toggle |

    @desktop
    Scenario: Number shortcuts pick entries in an open picker
      Given the model picker is open
      When the user presses mod+2
      Then the second model is chosen
      And no thread jump happens

    @backlog @desktop
    Scenario: Model shortcuts work in settings too
      Given the user is in settings
      When the user presses the model picker shortcut
      Then the model picker opens

    @desktop
    Scenario: Typing while a terminal starts stays in the composer
      Given the user is typing in the composer
      When a terminal starts on its own
      Then the composer keeps keyboard focus

    @desktop @backlog-desktop
    Scenario: Explicitly opening a terminal focuses it
      Given the terminal is closed
      When the user opens the terminal
      Then the terminal has keyboard focus

    @backlog @desktop @priority-high
    Scenario: A new thread puts focus in the composer
      When the user starts a new thread
      Then the composer has keyboard focus

    @backlog @desktop @priority-high
    Scenario: Typing with nothing focused goes to the composer
      Given the user is looking at a thread and no field has keyboard focus
      When the user types "h"
      Then the composer has keyboard focus
      And the draft reads "h"

    # Upstream #14595: keys typed faster than the focus settled landed ahead of the first one.
    @backlog @desktop
    Scenario: Fast typing with nothing focused arrives in order
      Given the user is looking at a thread and no field has keyboard focus
      When a dictation tool types "Testing 1, 2, 3." at 4 milliseconds a key
      Then the draft reads "Testing 1, 2, 3."

    @backlog @desktop
    Scenario Outline: Typing is left where it belongs
      Given the user is looking at a thread
      And <situation>
      When the user types "h"
      Then the composer's draft is unchanged

      Examples:
        | situation                                  |
        | another text field has keyboard focus      |
        | a button or a list row has keyboard focus  |
        | a menu or a dialog is open                 |
        | the key is pressed with a modifier held    |
        | the user is composing with an input method |

    @backlog @desktop
    Scenario: Pasting text with nothing focused goes to the composer
      Given the user is looking at a thread and no field has keyboard focus
      And the clipboard holds the text "npm test"
      When the user pastes
      Then the composer has keyboard focus
      And the draft reads "npm test"

    @backlog @desktop @priority-high
    Scenario: Coming back to the window puts focus in the composer
      Given the user is looking at a thread and keyboard focus was last outside any field
      When the user switches to another app and back
      Then the composer has keyboard focus

    @backlog @desktop
    Scenario Outline: Coming back to the window leaves focus with what takes typing
      Given the user is looking at a thread and <holder> has keyboard focus
      When the user switches to another app and back
      Then <holder> still has keyboard focus

      Examples:
        | holder                         |
        | the terminal drawer            |
        | a terminal in the right panel  |
        | a search field                 |

    @backlog @desktop
    Scenario Outline: Page keys in the composer scroll the conversation
      Given the composer has keyboard focus and the conversation is longer than the view
      When the user presses <key>
      Then the conversation scrolls <direction> by a page
      And the composer keeps keyboard focus

      Examples:
        | key      | direction |
        | PageUp   | up        |
        | PageDown | down      |

    # Upstream #25877: F6 moves between the workspace areas, as in Windows, VS Code and browsers.
    @backlog @desktop @priority-high
    Scenario Outline: F6 moves keyboard focus between the workspace areas
      Given the thread has its sidebar, conversation, composer, terminal and right panel open
      And keyboard focus is in the <from>
      When the user presses <keys>
      Then keyboard focus moves to the <to>
      And the conversation does not scroll

      Examples:
        | from         | keys         | to           |
        | sidebar      | F6           | conversation |
        | conversation | F6           | composer     |
        | composer     | Shift+F6     | conversation |
        | sidebar      | mod+F6       | conversation |
        | conversation | mod+Shift+F6 | sidebar      |

    # Upstream #25877: each area remembers the control the user left in it.
    @backlog @desktop
    Scenario: An area reached with F6 focuses the control last used in it
      Given the user last focused the commit button in the right panel
      And keyboard focus has since moved to the composer
      When the user presses F6 until the right panel is reached
      Then the commit button has keyboard focus

    # Upstream #25877: in settings F6 moves between the section list and the open section.
    @backlog @desktop
    Scenario: F6 in settings moves between the section list and the open section
      Given the user is in settings with the "General" section open
      And the section list has keyboard focus
      When the user presses F6
      Then keyboard focus is in the "General" section
      And Shift+F6 brings it back to the section list

    # Upstream #25877: opening the sidebar does not take focus; it says it opened instead.
    @backlog @desktop
    Scenario: Showing or hiding the sidebar leaves focus where it was
      Given the composer has keyboard focus
      When the user shows the sidebar with its shortcut
      Then the composer still has keyboard focus
      And a screen reader hears that the sidebar is shown

    # Upstream #33192: a prompt answered in the conversation took its focused control away, leaving focus nowhere.
    @backlog @desktop
    Scenario: Answering a prompt in the conversation puts focus back in the composer
      Given the agent asks for a password in the conversation
      When the user submits the password
      Then the composer has keyboard focus

    # Upstream #29179: returning to a thread with an open terminal moved focus away from the composer even when the composer had focus on leave.
    @backlog @desktop
    Scenario: Returning to a thread restores composer or terminal focus as left
      Given a thread has an open terminal pane and focus is in the composer
      When the user switches to another thread and then returns
      Then focus returns to the composer rather than jumping to the terminal pane
      And if focus was in the terminal pane when leaving, returning restores focus to the terminal pane

  Rule: Keyboard-only thread list

    @desktop @backlog-desktop
    Scenario: Tab reaches the thread list
      Given the thread list is visible
      When the user tabs into the thread list
      Then the current thread is highlighted for the keyboard

    @desktop @backlog-desktop
    Scenario Outline: Home and End jump to the ends of the thread list
      Given the thread list has keyboard focus on a middle thread
      When the user presses <key>
      Then the <edge> thread is highlighted

      Examples:
        | key  | edge  |
        | Home | first |
        | End  | last  |

    @desktop @backlog-desktop
    Scenario Outline: Enter and Space open the highlighted thread
      Given the thread list has keyboard focus on thread "B"
      When the user presses <key>
      Then thread "B" opens

      Examples:
        | key   |
        | Enter |
        | Space |

    # Upstream #13344: a thread or draft row the keyboard has reached shows where focus is.
    @backlog @desktop
    Scenario: The thread or draft row the keyboard has reached shows where focus is
      When the user moves the keyboard focus down the thread list
      Then the row the focus is on shows a visible focus mark

    @desktop @backlog-desktop
    Scenario: The menu key opens the highlighted thread's menu
      Given the thread list has keyboard focus on thread "B"
      When the user presses the menu key
      Then the menu for thread "B" opens beside it

    # Upstream #25877: the thread list is one tree with one Tab stop; Right and Left fold its groups.
    # Upstream #26690: the thread list went back to a list whose every row Tab reaches, keeping
    # Right and Left.
    @backlog @desktop
    Scenario Outline: Right and Left fold the thread list's project folders
      Given the thread list has keyboard focus on the project folder "shop"
      When the user presses <key>
      Then <result>

      Examples:
        | key   | result                                                     |
        | Left  | "shop" closes without opening a thread                     |
        | Right | "shop" opens, and a second Right moves to its first thread |

    # Upstream #26690: with one Tab stop a screen reader reached one thread and its buttons, then
    # left the sidebar, and each row read its title, status, buttons and branch as one name.
    @backlog @desktop
    Scenario: Tab goes through every thread and its buttons
      Given the thread list has keyboard focus on thread "B"
      When the user presses Tab past thread "B"'s own buttons
      Then keyboard focus is on the next row of the thread list

    # Upstream #26690: in browse mode a thread row reads as a button named by its title and
    # project, without entering focus mode.
    @backlog @desktop @priority-low
    Scenario: A screen reader browses the thread list without entering focus mode
      Given a screen reader is in browse mode
      When the user moves down onto thread "B"
      Then the screen reader reads thread "B" as a button named by its title and project

    # Upstream #25877: Tab from a thread reaches that thread's own buttons.
    @backlog @desktop
    Scenario: Tab from a thread reaches its own buttons
      Given the thread list has keyboard focus on thread "B"
      When the user presses Tab
      Then keyboard focus is on the first of thread "B"'s own buttons

    # Upstream #25877: F2 renames the focused thread.
    @backlog @desktop
    Scenario: F2 renames the focused thread
      Given the thread list has keyboard focus on thread "B"
      When the user presses F2
      Then thread "B"'s title can be edited in place

    # Upstream #25877: a menu opened from the keyboard starts on its first action, Space
    # chooses an action, and Tab closes it.
    @backlog @desktop
    Scenario: A thread menu opened from the keyboard can be used from the keyboard
      Given the thread list has keyboard focus on thread "B"
      When the user opens its menu with Shift+F10
      Then the menu's first action has keyboard focus
      And Space chooses the focused action
      And Tab closes the menu with focus back on thread "B"

    # Upstream #37727: menus opened from the keyboard on sidebar rows started with nothing selected.
    @backlog @desktop
    Scenario Outline: The menu of <row> opened from the keyboard starts on its first action
      Given the thread list has keyboard focus on <row>
      When the user opens its menu with Shift+F10 or the Menu key
      Then the menu's first action has keyboard focus and is read by a screen reader

      Examples:
        | row                             |
        | an unsent draft                 |
        | a project                       |
        | one of several selected threads |

  Rule: Keyboard-only settings navigation

    Background:
      Given the user is in settings

    @desktop @backlog-desktop
    Scenario: Down and Enter move to the next section
      Given the "General" section has keyboard focus
      When the user presses Down and then Enter
      Then the "Providers" section opens

    @desktop @backlog-desktop
    Scenario: Up and Space move to the previous section
      Given the "Providers" section has keyboard focus
      When the user presses Up and then Space
      Then the "General" section opens

    @desktop
    Scenario: Searching settings lists matching settings with their section
      When the user searches settings for "theme"
      Then each result names its section

    @desktop
    Scenario: A settings result opens from the keyboard
      Given the settings search lists "Theme"
      When the user presses Space on that result
      Then the section holding "Theme" opens with "Theme" highlighted

    @desktop
    Scenario: Nothing matches the settings search
      When the user searches settings for "qqqq"
      Then the user is told "No matching settings"

    @desktop
    Scenario: Escape clears the settings search
      Given the user searched settings for "theme"
      When the user presses Escape
      Then the settings search is empty
      And the section list is shown again

    @desktop
    Scenario: The search follows a query set elsewhere
      Given the user cleared the settings search with Escape
      When the app sets the settings search to "font"
      Then the settings search shows "font"

    @desktop
    Scenario: Leaving settings goes back to the thread
      Given the user opened settings from a thread
      When the user goes back from settings
      Then that thread is shown

    # Upstream #38731: closing Settings or Usage with Escape left the focus nowhere.
    @backlog @desktop
    Scenario Outline: Closing <page> with Escape puts the focus back where it was
      Given the user opened <page> with the keyboard from <opener>
      When the user closes it with Escape
      Then the focus is on <focus>

      Examples:
        | page     | opener                                         | focus                              |
        | Settings | its button in the sidebar                      | its button in the sidebar          |
        | Usage    | its button in the sidebar                      | its button in the sidebar          |
        | Usage    | the composer, with its shortcut                | the composer                       |
        | Settings | the command palette, opened from the composer  | the composer                       |

  Rule: Keyboard-only panels and window

    @desktop @backlog-desktop
    Scenario: A right panel tab is activated from the keyboard
      Given the right panel has "Diff" and "Files" tabs with "Diff" active
      When the user focuses the "Files" tab and presses Enter
      Then the "Files" tab is active

    # Upstream #14786: closing the right panel moves the focus out of it.
    @backlog @desktop @priority-low
    Scenario: Closing the right panel from the keyboard leaves the focus on its toggle
      Given the focus is inside the right panel
      When the user closes the right panel
      Then the focus is on the control that opens the right panel
      And Tab does not reach the controls of the closing panel

    @desktop @backlog-desktop
    Scenario Outline: Window controls are announced by name
      Then the window control "<name>" is available to assistive technology

      Examples:
        | name     |
        | Close    |
        | Minimize |
        | Maximize |

    # Upstream #32569: closing the right panel by its shortcut left focus on the panel's toggle.
    @backlog @desktop
    Scenario: Closing the right panel returns focus to where it was
      Given the user is typing in the composer
      When the user opens the right panel with its shortcut and closes it again
      Then focus is back in the composer

    # Upstream #31710: returning to the window moved the caret to the composer and cleared the text selected in a reply.
    @desktop @backlog
    Scenario: Text selected in a reply is still selected after visiting another window
      Given the user selected a sentence in a reply
      When the user switches to another window and comes back
      Then the sentence is still selected
      But with nothing selected, coming back puts the caret in the composer

  Rule: The conversation and the palette are announced

    # Proved by tst_CommandPalette.qml (test_rowsAreNamedListItems), not yet by a step (hal-c2/hal-c2#213).
    @desktop @backlog-desktop @backlog-mobile @backlog-tui
    Scenario: Command palette entries are announced by their title
      Given the command palette is open
      Then each entry is a list item named by its title, then its description and shortcut

    # Proved by tst_Timeline.qml (test_workLinesAreNamed), not yet by a step (hal-c2/hal-c2#213).
    @desktop @backlog-desktop @backlog-mobile @backlog-tui @priority-low
    Scenario: Tool calls and subagents in the timeline are announced
      Given the timeline shows tool calls and a subagent
      Then each tool call is announced by its label
      And a subagent is announced by its title, its status and its latest line, as a link when it has a thread

    # A switch that does not report its state reads as off to a screen reader.
    @backlog @desktop @mobile @priority-low
    Scenario Outline: A switch tells screen readers whether it is on, off or mixed
      Given a switch is <state>
      When a screen reader reads the switch
      Then it is announced as <announced>

      Examples:
        | state     | announced |
        | on        | on        |
        | off       | off       |
        | partly on | mixed     |

    @backlog @desktop @mobile @priority-low
    Scenario Outline: Turning a switch announces its new state
      Given a screen reader is following a switch that is <before>
      When the user turns the switch <after>
      Then the screen reader announces it as <after>

      Examples:
        | before | after |
        | off    | on    |
        | on     | off   |

    # Upstream #26692: entering the message composer announced "Message" twice to screen readers.
    @backlog @desktop @priority-low
    Scenario: Screen readers announce the composer once without duplicating "Message"
      Given a screen reader is active
      When focus moves into the message composer
      Then the composer's accessible label is announced once without repeating "Message"

  # Upstream #23780: a screen reader's heading wrap landed mid-thread, because only rows near the
  # view were there to be read.
  Rule: A long thread can be read from end to end

    @backlog @desktop
    Scenario Outline: A screen reader wraps to the first and last message of a long thread
      Given a screen reader is running in a thread of 400 messages, scrolled to the middle
      When the user moves to the <direction> heading past the <end>
      Then the screen reader lands on the thread's <target> message
      And it does so after a thread switch or a restart too

      Examples:
        | direction | end            | target |
        | next      | last message   | first  |
        | previous  | first message  | last   |

    @backlog @desktop @priority-low
    Scenario: A folded automation prompt or agent message still has its heading
      Given a scheduled task's thread starts with its automation prompt folded
      When a screen reader moves through the thread's headings
      Then the first heading is "Automation", outside the fold
      And a folded message from another agent is headed by that agent's name

  Rule: Thread status changes are spoken

    # Upstream #23752: the open thread had no live region; its status changes were silent.
    @backlog @desktop @mobile
    Scenario Outline: A screen reader hears the open thread's status change
      Given a screen reader is running with "Fix checkout" open
      When the thread <change>
      Then the screen reader hears "<spoken>" once

      Examples:
        | change                     | spoken           |
        | starts working             | Working          |
        | asks for an approval       | Needs approval   |
        | asks the user a question   | Needs your input |
        | finishes its run           | Done             |
        | fails its run              | Failed           |
        | is stopped                 | Stopped          |

    # Upstream #23752: opening a thread reads its title, not its old status.
    @backlog @desktop @mobile
    Scenario: Opening a thread does not replay its status
      Given a screen reader is running
      When the user opens a thread that finished earlier
      Then the screen reader does not hear "Done"

    # Upstream #23839: background threads were silent while the sidebar was collapsed, and said
    # "Done" without their title while it was open.
    @backlog @desktop @mobile
    Scenario Outline: A screen reader hears which background thread changed, sidebar open or not
      Given a screen reader is running with "Update README" open
      And the sidebar is <sidebar>
      When the background thread "Fix checkout" <change>
      Then the screen reader hears "<spoken>: Fix checkout" once

      Examples:
        | sidebar   | change               | spoken         |
        | collapsed | finishes its run     | Done           |
        | open      | finishes its run     | Done           |
        | collapsed | asks for an approval | Needs approval |
        | open      | fails its run        | Failed         |

    # Upstream #23839: connecting or a snoozed thread read out every thread's status.
    @backlog @desktop @mobile @priority-low
    Scenario Outline: Background threads stay quiet when nothing new happened to them
      Given a screen reader is running
      When <event>
      Then no background thread's status is spoken

      Examples:
        | event                                              |
        | the client connects and loads the thread list      |
        | a snoozed thread finishes its run before its timer |
        | a thread is marked unread                          |

    # Upstream #23676: a thread switch by shortcut read only "Message" for every thread.
    @backlog @desktop @mobile
    Scenario: A screen reader hears which thread a switch landed on
      Given a screen reader is running
      When the user switches to "Fix checkout" with the next-thread shortcut
      Then the focused composer is announced as "Message Fix checkout"

    # Upstream #23676: settling, cycling providers and open in editor gave no spoken feedback.
    @backlog @desktop @priority-low
    Scenario Outline: Shortcuts that do not move focus are spoken
      Given a screen reader is running
      When the user <action>
      Then the screen reader hears "<spoken>"

      Examples:
        | action                                         | spoken                            |
        | settles the open thread                        | Settled 1 thread, Ctrl+Z to undo  |
        | cycles the model picker to the next provider   | Claude                            |
        | picks "Claude Sonnet 5.5" by its number        | Model: Claude Sonnet 5.5          |
        | opens the project in the preferred editor      | Opened in VS Code                 |
