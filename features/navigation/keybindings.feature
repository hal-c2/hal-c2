# Sources:
#   https://github.com/pingdotgg/t3code/pull/35189
#   https://github.com/pingdotgg/t3code/pull/26433
#   https://github.com/pingdotgg/t3code/pull/28319
#   https://github.com/pingdotgg/t3code/pull/23519
#   https://github.com/pingdotgg/t3code/pull/19055
#   https://github.com/pingdotgg/t3code/pull/19928
#   https://github.com/pingdotgg/t3code/pull/16694
#   https://github.com/pingdotgg/t3code/pull/14475
#   https://github.com/pingdotgg/t3code/pull/22607
#   https://github.com/pingdotgg/t3code/pull/22905
#   https://github.com/pingdotgg/t3code/pull/25860
#   docs/user/keybindings.md
#   https://github.com/pingdotgg/t3code/pull/9434 (usage.open, mod+u outside a terminal)
#   packages/contracts/src/keybindings.ts (every static command id and script.<id>.run)
#   packages/shared/src/keybindings.ts (DEFAULT_KEYBINDINGS)
#   apps/web/src/keybindings.ts (layout letters, AltGr, esc, last matching rule, shadowed labels, shortcut labels)
#   apps/desktop-qt/parity/web-parity.test.ts (all 35 keymap rows)
#   apps/desktop-qt/src/native/KeybindingController.cpp (the desktop's keymap and its native commands)
#   packages/qml/HalC2/Bricks/ShellWindow.qml (window shortcuts, standing down for a focused page or terminal)
#   apps/desktop-qt/tests/native/features/KeybindingSteps.cpp (runs the @desktop scenarios against a fake MC)
#   apps/desktop-qt/src/native/TerminalController.cpp (terminal.split, terminal.splitVertical on the focused terminal)
#   apps/web/src/components/Sidebar.tsx (thread.previous, thread.next and thread.jump follow the sidebar's order)
#   packages/qml/HalC2/Bricks/ModelPicker.qml (modelPicker.previousProvider, nextProvider and jump.1-9 while the picker is open)
#   Keybinding ids: sidebar.toggle, navigation.back, navigation.forward, tabs.next,
#   tabs.previous (plugins/plugin-contributions.feature), terminal.toggle,
#   terminal.split, terminal.splitVertical, terminal.new, terminal.close, rightPanel.toggle,
#   threadPanel.toggle, rightPanel.toggleMaximized, rightPanel.close, pullRequest.copyNumber,
#   diff.toggle, preview.toggle, preview.refresh, preview.focusUrl, preview.zoomIn,
#   preview.zoomOut, preview.resetZoom, commandPalette.toggle, filePicker.toggle,
#   projectSearch.toggle, theme.select, appearance.cycle, shellLayout.back,
#   themeEditor.toggle (plugins/theme-editor.feature), composer.stash,
#   composer.sendAlternate, composer.sendBackground, composer.host, composer.effort,
#   composer.increaseEffort, composer.decreaseEffort,
#   composer.mode, composer.workspace, composer.previousWorktree, composer.branch, chat.new,
#   chat.newLocal, editor.openFavorite, modelPicker.toggle, modelPicker.previousProvider,
#   modelPicker.nextProvider, modelPicker.jump.1-9, thread.stop, thread.forceStop, thread.steerQueuedMessage,
#   thread.editQueuedMessage, thread.previous, thread.next, thread.copyReference, thread.find,
#   thread.settle, thread.pin, thread.undo, thread.jump.1-9, script.<id>.run,
#   stage.moveTab, stage.toggleFocus, stage.nextPane, stage.dismiss, stage.layout.* (desktop only)
#   apps/web/src/routes/_chat.tsx (thread shortcuts wait for the command palette; one project needs no chooser)
#   https://github.com/pingdotgg/t3code/pull/28091
#   https://github.com/pingdotgg/t3code/pull/24134
#   https://github.com/pingdotgg/t3code/pull/33987
#   https://github.com/pingdotgg/t3code/pull/26408
#   https://github.com/pingdotgg/t3code/pull/23568

Feature: Keybindings
  Every command has an id, and most have a default shortcut that only applies in a given
  context. "mod" is Command on macOS and Ctrl everywhere else.

  # Upstream #26433: thread navigation shortcuts work from the terminal and macOS composer.
  @tui @priority-high
  Scenario: Thread shortcuts work from the terminal
    Given the terminal has focus and the binding permits terminal use
    When the user invokes a previous, next or numbered thread shortcut
    Then the app changes threads without sending keystrokes to the shell

  # Upstream #26433: thread navigation shortcuts work from the terminal and macOS composer.
  @backlog @priority-high
  Scenario: Thread navigation takes precedence over macOS text movement
    Given a thread shortcut also moves the insertion point on macOS
    When the user invokes it while composing
    Then the app switches threads

  # Upstream #28319: PageUp and PageDown shortcut labels no longer read Pageup and Pagedown.
  @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: Page keys keep their standard names
    When the user reads shortcuts bound to PageUp and PageDown
    Then the key names read "PageUp" and "PageDown"

  Rule: Every default binding runs its command in its context

    @desktop
    Scenario Outline: A default binding runs its command
      Given no custom keybindings
      And the user is <context>
      When the user presses <key>
      Then the command "<command>" runs

      Examples: Run by the desktop shell or handed to the page
        | command                      | key                 | context                    | status  |
        | sidebar.toggle               | mod+b               | anywhere                   | aligned |
        | navigation.back              | mod+[               | outside a terminal         | aligned |
        | navigation.forward           | mod+]               | outside a terminal         | aligned |
        | terminal.toggle              | mod+j               | anywhere                   | aligned |
        | rightPanel.toggle            | mod+alt+b           | anywhere                   | aligned |
        | diff.toggle                  | mod+d               | outside a terminal         | aligned |
        | commandPalette.toggle        | mod+k               | outside a terminal         | aligned |
        | filePicker.toggle            | mod+p               | outside a terminal         | aligned |
        | projectSearch.toggle         | mod+shift+f         | outside a terminal         | aligned |
        | theme.select                 | mod+alt+a           | outside a terminal         | aligned |
        | chat.new                     | mod+n               | outside a terminal         | aligned |
        | chat.newLocal                | mod+shift+n         | outside a terminal         | aligned |
        | modelPicker.toggle           | mod+shift+m         | outside a terminal         | aligned |
        | editor.openFavorite          | mod+o               | anywhere                   | aligned |
        | thread.previous              | mod+shift+[         | anywhere                   | aligned |
        | thread.next                  | mod+shift+]         | anywhere                   | aligned |
        | thread.copyReference         | mod+shift+c         | outside a terminal         | aligned |
        | thread.settle                | mod+shift+s         | outside a terminal         | aligned |
        | thread.pin                   | mod+shift+p         | outside a terminal         | aligned |
        | modelPicker.previousProvider | mod+shift+arrowup   | with the model picker open | aligned |
        | modelPicker.nextProvider     | mod+shift+arrowdown | with the model picker open | aligned |
        | modelPicker.jump.1           | mod+1               | with the model picker open | aligned |
        | modelPicker.jump.2           | mod+2               | with the model picker open | aligned |
        | modelPicker.jump.3           | mod+3               | with the model picker open | aligned |
        | modelPicker.jump.4           | mod+4               | with the model picker open | aligned |
        | modelPicker.jump.5           | mod+5               | with the model picker open | aligned |
        | modelPicker.jump.6           | mod+6               | with the model picker open | aligned |
        | modelPicker.jump.7           | mod+7               | with the model picker open | aligned |
        | modelPicker.jump.8           | mod+8               | with the model picker open | aligned |
        | modelPicker.jump.9           | mod+9               | with the model picker open | aligned |
        | terminal.new                 | mod+n               | in a terminal              | aligned |
        | terminal.close               | mod+w               | in a terminal              | aligned |
        | terminal.split               | mod+d               | in a terminal              | aligned |
        | terminal.splitVertical       | mod+shift+d         | in a terminal              | aligned |
        | rightPanel.close             | mod+w               | outside a terminal         | aligned |
        | pullRequest.copyNumber       | mod+shift+k         | outside a terminal         | aligned |
        | appearance.cycle             | mod+alt+shift+a     | outside a terminal         | aligned |
        | thread.steerQueuedMessage    | mod+shift+enter     | outside a terminal         | aligned |
        | chat.new                     | mod+shift+o         | outside a terminal         | aligned |
        | composer.host                | mod+shift+h         | outside a terminal         | aligned |
        | composer.effort              | mod+shift+e         | outside a terminal         | aligned |
        | composer.mode                | mod+shift+a         | outside a terminal         | aligned |
        | composer.workspace           | mod+shift+x         | outside a terminal         | aligned |
        | composer.branch              | mod+shift+g         | outside a terminal         | aligned |
        | composer.stash               | mod+s               | outside a terminal         | aligned |
        | composer.previousWorktree    | mod+shift+l         | outside a terminal         | aligned |
        | preview.toggle               | mod+shift+j         | anywhere                   | aligned |
        | thread.jump.1                | mod+1               | anywhere                   | aligned |
        | thread.jump.2                | mod+2               | anywhere                   | aligned |
        | thread.jump.3                | mod+3               | anywhere                   | aligned |
        | thread.jump.4                | mod+4               | anywhere                   | aligned |
        | thread.jump.5                | mod+5               | anywhere                   | aligned |
        | thread.jump.6                | mod+6               | anywhere                   | aligned |
        | thread.jump.7                | mod+7               | anywhere                   | aligned |
        | thread.jump.8                | mod+8               | anywhere                   | aligned |
        | thread.jump.9                | mod+9               | anywhere                   | aligned |

      Examples: Run only where their condition holds
        | command                   | key             | context                           | status  |
        | thread.editQueuedMessage  | alt+arrowup     | in the composer                   | aligned |
        | composer.sendAlternate    | mod+enter       | in the composer while a turn runs | aligned |
        | composer.sendBackground   | mod+alt+enter   | in the composer of a new thread   | aligned |
        | thread.undo               | mod+z           | outside text fields and terminals | aligned |
        | shellLayout.back          | mod+alt+shift+b | trying another layout             | aligned |

      # Terminals, the page in the preview, the diff and the files have a find of their own.
      Examples: Run only where nothing else finds
        | command     | key   | context                                                                                     | status  |
        | thread.find | mod+f | outside terminals, the preview, the diff and files, and text fields other than the composer | aligned |

      # preview.refresh, focusUrl and the zoom keys act on the page in the in-app browser
      # (BrowserPanel), so only while it has the keyboard; elsewhere mod+= zooms the app.
      Examples: Run on the page in a browser tab
        | command                   | key             | context                           | status  |
        | preview.refresh           | mod+r           | in the preview                    | aligned |
        | preview.focusUrl          | mod+l           | in the preview                    | aligned |
        | preview.zoomIn            | mod+=           | in the preview                    | aligned |
        | preview.zoomIn            | mod++           | in the preview                    | aligned |
        | preview.zoomOut           | mod+-           | in the preview                    | aligned |
        | preview.resetZoom         | mod+0           | in the preview                    | aligned |

    @desktop
    Scenario Outline: macOS uses Mac-standard default bindings
      Given the user is on macOS
      And no custom keybindings
      And the user is <context>
      When the user presses <key>
      Then the command "<command>" runs

      Examples:
        | command              | key               | context            |
        | sidebar.toggle       | mod+ctrl+s        | anywhere           |
        | rightPanel.toggle    | mod+alt+i         | anywhere           |
        | terminal.toggle      | ctrl+`            | anywhere           |
        | diff.toggle          | mod+shift+d       | outside a terminal |
        | composer.stash       | mod+alt+s         | outside a terminal |
        | stage.moveTab        | mod+ctrl+m        | outside a terminal |
        | thread.settle        | mod+alt+shift+s   | outside a terminal |
        | thread.pin           | mod+ctrl+p        | outside a terminal |
        | thread.copyReference | mod+alt+c         | outside a terminal |
        | editor.openFavorite  | mod+alt+o         | anywhere           |
        | filePicker.toggle    | mod+shift+o       | outside a terminal |
        | thread.previous      | mod+alt+arrowup   | anywhere           |
        | thread.next          | mod+alt+arrowdown | anywhere           |
        | tabs.previous        | mod+shift+[       | outside a terminal |
        | tabs.next            | mod+shift+]       | outside a terminal |
        | composer.branch      | mod+shift+b       | outside a terminal |
        | thread.stop          | mod+.             | outside a terminal |
        | settings.open        | mod+,             | outside a terminal |

    # Upstream #14475: thread jumps no longer overlap model picker jumps
    @backlog @desktop @priority-low
    Scenario: With the model picker open a number jump picks a model, not a thread
      Given the model picker is open
      When the user presses mod+2
      Then the second model is picked
      And the selected thread does not change

    # rightPanel.toggleMaximized is Open in centre on the desktop: the right panel's tab
    # goes to the thread's centre and back (desktop/stage.feature, which also has the
    # desktop-only stage.* commands and their mod+alt+s and mod+alt+f defaults).
    @desktop
    Scenario Outline: A command with no default binding can still be bound
      Given no custom keybindings
      Then "<command>" has no shortcut
      When the user binds "<command>" to <key>
      And the user presses <key>
      Then the command "<command>" runs

      Examples:
        | command                    | key         |
        | thread.stop                | mod+shift+. |
        | threadPanel.toggle         | mod+alt+t   |
        | rightPanel.toggleMaximized | mod+alt+m   |
        | script.test.run            | mod+alt+r   |

    # Upstream #16694: assign a thread details panel shortcut
    @backlog @desktop @priority-low
    Scenario: The thread details panel has a default shortcut that a saved one overrides
      Given no custom keybindings
      When the user presses mod+shift+b outside a terminal
      Then the command "threadPanel.toggle" runs
      And pressing mod+shift+b in a terminal does not toggle the thread details panel
      And a command the user bound to mod+shift+b earlier keeps that key

    # Upstream #19928: composer.increaseEffort and composer.decreaseEffort have no default key.
    @backlog @desktop
    Scenario Outline: The effort step commands can be bound
      Given no custom keybindings
      Then "<command>" has no shortcut
      When the user binds "<command>" to <key>
      And the user presses <key> in the composer
      Then the composer's effort steps <direction>

      Examples:
        | command                 | key   | direction |
        | composer.increaseEffort | alt+= | up        |
        | composer.decreaseEffort | alt+- | down      |

    @desktop
    Scenario: A binding outside its context does nothing
      Given the user is in a terminal
      When the user presses mod+k
      Then the command palette does not open
      And the terminal receives the key

    @desktop
    Scenario: The same key runs different commands in different contexts
      Given the user is in a terminal
      When the user presses mod+d
      Then the terminal splits
      But the diff panel does not toggle

    # Upstream #9434: add usage page keybinding
    @desktop @backlog
    Scenario: The usage shortcut opens usage from the composer
      Given no custom keybindings
      And the user is typing in the composer
      When the user presses mod+u
      Then the usage page opens

    # Upstream #9434: add usage page keybinding
    @desktop @backlog
    Scenario: The usage shortcut does nothing in a terminal
      Given the user is in a terminal
      When the user presses mod+u
      Then the usage page does not open
      And the terminal receives the key

    # Upstream #22905: the shortcut handlers and the palette never knew whether Usage was open,
    # so a binding conditioned on "usagePageOpen" never matched and the second press stayed.
    @desktop @backlog @priority-low
    Scenario: A custom usage shortcut can toggle Usage by going back
      Given mod+u is bound to "usage.open" when "!usagePageOpen"
      And mod+u is bound to "navigation.back" when "usagePageOpen"
      And the user is on thread "A"
      When the user presses mod+u
      Then the usage page opens
      When the user presses mod+u again
      Then the user is back on thread "A"

    # Upstream #24134: the sidebar toggle and thread navigation took "editableFocus" as false,
    # so a binding meant only for outside text fields fired while typing.
    @desktop @backlog @priority-low
    Scenario Outline: A shortcut bound to apply outside text fields stays out of the way while typing
      Given mod+k is bound to "<command>" when "!editableFocus"
      And the user is typing in <field>
      When the user presses mod+k
      Then "<command>" does not run
      And the key goes to <field>

      Examples:
        | command          | field                |
        | sidebar.toggle   | the composer         |
        | thread.next      | the file editor      |
        | thread.jump.1    | a settings text field |

  Rule: The desktop shell honours the web keymap

    The desktop shell runs every command it has itself, from a window shortcut. A key with
    no native command in the current focus stays with the focused control; nothing is handed
    to the page. Each row states whether that works today.

    @desktop
    Scenario Outline: A web shortcut works from the native chrome
      Given the native chrome has keyboard focus
      When the user presses <key>
      Then "<command>" behaves as it does in the web app

      Examples: aligned
        | command                   | key         | status  | note                                      |
        | chat.new                  | mod+n       | aligned | the shell starts a new thread             |
        | chat.newLocal             | mod+shift+n | aligned | the shell starts a new thread in place    |
        | commandPalette.toggle     | mod+k       | aligned | the shell opens the command palette       |
        | terminal.toggle           | mod+j       | aligned | the shell toggles the terminal drawer     |
        | sidebar.toggle            | mod+b       | aligned | the shell toggles the sidebar             |
        | rightPanel.toggle         | mod+alt+b   | aligned | the shell toggles the right panel         |
        | diff.toggle               | mod+d       | aligned | the shell toggles the Diff tab            |
        | navigation.back           | mod+[       | aligned | the shell goes back                       |
        | navigation.forward        | mod+]       | aligned | the shell goes forward                    |
        | thread.previous           | mod+shift+[ | aligned | the shell opens the sidebar's previous    |
        | thread.next               | mod+shift+] | aligned | the shell opens the sidebar's next        |
        | filePicker.toggle         | mod+p       | aligned | the shell opens the palette on files      |
        | projectSearch.toggle      | mod+shift+f | aligned | the shell opens the palette's text search |
        | theme.select              | mod+alt+a   | aligned | the shell opens the palette on themes     |
        | modelPicker.toggle        | mod+shift+m | aligned | the shell toggles the composer's picker   |
        | editor.openFavorite       | mod+o       | aligned | the shell opens the preferred editor      |
        | thread.copyReference      | mod+shift+c | aligned | the shell copies the thread's reference   |
        | thread.find               | mod+f       | aligned | the shell opens the thread's find bar     |
        | thread.settle             | mod+shift+s | aligned | the shell settles the thread              |
        | thread.pin                | mod+shift+p | aligned | the shell pins the thread                 |
        | thread.jump.1             | mod+1       | aligned | the shell opens the sidebar's first       |
        | thread.jump.9             | mod+9       | aligned | the shell opens the sidebar's ninth       |
        | composer.effort           | mod+shift+e | aligned | the composer opens its effort picker      |
        | composer.mode             | mod+shift+a | aligned | the composer opens its mode picker        |
        | composer.host             | mod+shift+h | aligned | the composer opens its host picker        |
        | composer.workspace        | mod+shift+x | aligned | the composer opens its workspace picker   |
        | composer.branch           | mod+shift+g | aligned | the composer opens its branch picker      |
        | composer.stash            | mod+s       | aligned | the composer stashes its prompt           |
        | composer.previousWorktree | mod+shift+l | aligned | the draft takes the previous worktree     |
        | preview.toggle            | mod+shift+j | aligned | the shell toggles the Previews tab        |

      @backlog
      Examples: backlog
        | command                   | key           | status  | note                                                  |
        | terminal.split            | mod+d         | backlog | only applies with terminal focus                      |
        | plan and build toggle     | shift+tab     | backlog | the native composer does not handle it                |
        | prompt history            | arrowup       | backlog | the native composer does not recall prompts           |
        | composer.sendAlternate    | mod+enter     | backlog | the window shortcut takes it and loses composer focus |
        | composer.sendBackground   | mod+alt+enter | backlog | the window shortcut takes it and loses composer focus |
        | thread.editQueuedMessage  | alt+arrowup   | backlog | only applies with composer focus                      |

      @dropped
      Examples: n/a
        | command                      | key                 | status | note                                     |
        | modelPicker.previousProvider | mod+shift+arrowup   | n/a    | the native picker has its own arrow keys |
        | modelPicker.nextProvider     | mod+shift+arrowdown | n/a    | the native picker has its own arrow keys |

    # The desktop has no embedded page to hold focus.
    @dropped @desktop
    Scenario: Window shortcuts stand down while the page has focus
      Given the page has keyboard focus
      When the user presses mod+r
      Then the page handles the key itself
      And the desktop shell does not forward it a second time

    @desktop
    Scenario: Keys without a modifier are never taken by the window
      Given the composer has keyboard focus
      When the user presses Enter
      Then the composer receives the key

  Rule: Platform modifiers

    @desktop
    Scenario Outline: mod means the platform's primary modifier
      Given the user is on <platform>
      When the user presses <physical> and K
      Then the command palette opens

      Examples:
        | platform | physical |
        | macOS    | Command  |
        | Linux    | Ctrl     |
        | Windows  | Ctrl     |

    @desktop
    Scenario: Ctrl stays Ctrl on macOS
      Given the user is on macOS
      And "chat.new" is bound to ctrl+n
      When the user presses Command and N
      Then no new thread starts

    @backlog @desktop
    Scenario: A shortcut follows the letter the keyboard layout types
      Given the user's layout types "k" on the physical key where QWERTY has "l"
      When the user presses mod and that key
      Then the command bound to mod+k runs
      And the command bound to mod+l does not

    @backlog @desktop
    Scenario: A shortcut still works on a layout that does not type Latin letters
      Given the user's layout is Russian
      And the physical key that types "k" on QWERTY types a Cyrillic letter
      When the user presses mod and that key
      Then the command bound to mod+k runs

    @backlog @desktop
    Scenario: AltGr typing a symbol does not run a shortcut
      Given the user is on Windows with a layout where AltGr+Q types "@"
      And a command is bound to ctrl+alt+q
      When the user types "@" with AltGr
      Then the command does not run
      And the character is typed

    @backlog @desktop @priority-low
    Scenario: A binding written with esc is the Escape key
      Given "diff.toggle" is bound to "mod+esc"
      When the user presses mod and Escape
      Then the command "diff.toggle" runs

    @backlog @desktop @priority-low
    Scenario: A shadowed command shows no shortcut
      Given "diff.toggle" is bound to mod+shift+y
      And later "chat.new" is bound to mod+shift+y in the same context
      When the user looks at the shortcut shown beside "diff.toggle"
      Then no shortcut is shown for it
      And "chat.new" shows mod+shift+y

    @desktop
    Scenario Outline: Shortcuts are written the way the platform writes them
      Given the user is on <platform>
      When a shortcut for <chord> is displayed
      Then it reads "<label>"

      Examples:
        | platform | chord                      | label        |
        | macOS    | mod+shift+k                | ⇧⌘K          |
        | macOS    | ctrl+alt+up                | ⌃⌥Up         |
        | macOS    | mod+ctrl+alt+shift+x       | ⌃⌥⇧⌘X        |
        | macOS    | mod+ctrl+s                 | ⌃⌘S          |
        | macOS    | mod+alt+i                  | ⌥⌘I          |
        | macOS    | mod+alt+shift+s            | ⌥⇧⌘S         |
        | macOS    | ctrl+`                     | ⌃`           |
        | macOS    | mod+.                      | ⌘.           |
        | macOS    | mod+,                      | ⌘,           |
        | Linux    | mod+shift+k                | Ctrl+Shift+K |
        | Windows  | ctrl+alt+shift+meta+space  | Ctrl+Alt+Shift+Meta+Space |
        | Linux    | mod+esc                    | Ctrl+Esc     |

    # Upstream #26408: on layouts with a dedicated "+" key, Ctrl + "+" matched the US key at that
    # spot, such as "]" for go forward, so the app never zoomed.
    @backlog @desktop
    Scenario: Ctrl + "+" zooms on a layout with its own plus key
      Given the user's layout is German, where "+" is on the key QWERTY has as "]"
      When the user presses Ctrl and "+"
      Then the app zooms in
      And it does not go forward

  Rule: What the commands do

    @desktop
    Scenario: Undo reverses the last sidebar action
      Given the user settled a thread from the sidebar
      When the user presses mod+z within 5 seconds
      Then the thread is no longer settled

    @desktop
    Scenario: Consecutive sidebar actions of the same kind undo together
      Given the user snoozed three threads one after another
      When the user presses mod+z
      Then all three threads are awake again

    @desktop
    Scenario: Undo expires after 5 seconds
      Given the user pinned a thread 6 seconds ago
      When the user presses mod+z
      Then the thread stays pinned

    @desktop
    Scenario: Undo leaves text fields alone
      Given the user settled a thread from the sidebar
      And the composer has keyboard focus
      When the user presses mod+z
      Then the composer's own undo runs
      And the thread stays settled

    # Upstream #22607: right after a settle, snooze, archive or unpin, mod+z undoes it even from the
    # composer, until the user types or presses another key. Replaces the scenario above once the
    # desktop carries it.
    @backlog @desktop @priority-high
    Scenario: Undo right after a sidebar action works from the composer
      Given the user settled a thread from the sidebar
      And the composer has keyboard focus and holds a saved draft
      When the user presses mod+z
      Then the thread is no longer settled
      And the draft is unchanged

    # Upstream #22607: holding the undo shortcut undoes one action.
    @backlog @desktop
    Scenario: Holding mod+z undoes only the last sidebar action
      Given the user settled a thread from the sidebar
      And the composer has keyboard focus and holds a draft the user typed earlier
      When the user holds mod+z
      Then the thread is no longer settled
      And the draft is unchanged

    @desktop
    Scenario: Back and forward move through visited threads like browser history
      Given the user opened thread "A" and then thread "B"
      When the user goes back
      Then thread "A" is shown
      When the user goes forward
      Then thread "B" is shown

    # Upstream #28091: the desktop's two-finger sideways swipe goes back and forward through
    # visited threads when nothing under the pointer can scroll that way.
    @backlog @desktop
    Scenario: A sideways trackpad swipe moves through visited threads
      Given the user opened thread "A" and then thread "B"
      When the user swipes sideways with two fingers over the conversation
      Then thread "A" is shown

    # Upstream #28091: a sideways scroll in a diff or file view switched threads even though the
    # content still had room to scroll.
    @backlog @desktop
    Scenario Outline: A sideways swipe over content that can still scroll scrolls it
      Given the user opened thread "A" and then thread "B"
      And <pane> in "B" has long lines that can scroll further in the swipe's direction
      When the user swipes sideways with two fingers over it
      Then the content scrolls
      And thread "B" is still shown

      Examples:
        | pane          |
        | the diff      |
        | the file view |

    # Upstream #28091: a swipe that began as a scroll stays one through the edge; a fresh swipe at
    # the edge navigates.
    @backlog @desktop @priority-low
    Scenario: A swipe that starts as a scroll stays a scroll until the fingers lift
      Given the user is scrolling the diff in "B" sideways with two fingers
      When the diff reaches its edge before the fingers lift
      Then thread "B" is still shown
      When the user starts a new sideways swipe at that edge
      Then the previous thread is shown

    # Upstream #23519: going back could show a thread the sidebar had filtered out, hidden past
    # its preview limit or scrolled away.
    @backlog @desktop
    Scenario: Going back or forward shows the thread in the sidebar
      Given the user opened thread "A" in "shop" and then thread "B" in "docs"
      And the sidebar is filtered to "docs", with "A" past the threads it shows of "shop"
      When the user goes back
      Then the sidebar's filter widens to show "shop"
      And "A" is listed and scrolled into view
      But while the sidebar holds a search, "A" is shown once the search is cleared

    @desktop
    Scenario: A new thread may ask which project to use
      Given the user has several projects and none is in scope
      When the user starts a new thread
      Then the user is asked to choose a project

    @desktop
    Scenario: A new local thread skips the project chooser
      Given the user has several projects
      When the user starts a new local thread
      Then a new thread starts in the current project without asking

    @backlog @desktop @priority-high
    Scenario: A new thread starts at once when there is only one project to choose
      Given the user has one project
      When the user starts a new thread
      Then a new thread starts in that project without asking

    # Upstream #19055: the new-thread shortcuts the palette lists now run from it (command-palette.feature,
    # "A new-thread shortcut the palette lists runs while the palette is open"), so chat.new and
    # chat.newLocal no longer wait.
    @backlog @desktop
    Scenario Outline: Thread shortcuts wait while the command palette is open
      Given the command palette is open
      When the user presses the shortcut for "<command>"
      Then "<command>" does not run

      Examples:
        | command        |
        | thread.undo    |
        | preview.toggle |

    @desktop
    Scenario Outline: Closing with mod+w closes the innermost thing first
      Given <open>
      When the user presses mod+w
      Then <closed>

      Examples:
        | open                                              | closed                            |
        | a focused terminal and an open right panel tab    | the focused terminal closes       |
        | an active right panel tab and no focused terminal | the active right panel tab closes |
        | nothing but the window                            | the window closes                 |

    # Upstream #25860: with no tab left, mod+w closed the window, which on Windows and Linux also
    # quit the app. The window's close button and Quit still close it. This replaces the passing
    # "the window closes" row above once the desktop follows.
    @backlog @desktop @priority-high
    Scenario: mod+w with nothing left to close leaves the window open
      Given no terminal is focused and the right panel has no tab
      When the user presses mod+w
      Then the window stays open

    @desktop
    Scenario: Steering the first queued message
      Given a turn is running and two messages are queued
      When the user presses mod+shift+enter
      Then the first queued message is sent as a steer
      And the second stays queued

    @desktop
    Scenario: The terminal shortcut shows and hides the thread's terminal
      Given the thread's terminal is hidden
      When the user presses mod+j
      Then the thread's terminal is shown
      When the user presses mod+j again
      Then the thread's terminal is hidden

    @desktop
    Scenario Outline: Terminal shortcuts open the terminal when it is hidden
      Given the thread's terminal is hidden
      When the user runs "<command>"
      Then the thread's terminal is shown with <result>

      Examples:
        | command                | result                          |
        | terminal.new           | a new terminal                  |
        | terminal.split         | a second terminal side by side  |
        | terminal.splitVertical | a second terminal stacked below |

    @desktop
    Scenario Outline: Terminal shortcuts act on the focused terminal
      Given a terminal in the thread has keyboard focus
      When the user presses <key>
      Then <result>

      Examples:
        | key         | result                                       |
        | mod+n       | a new terminal opens instead of a new thread |
        | mod+w       | the focused terminal closes                  |
        | mod+d       | a second terminal opens side by side         |
        | mod+shift+d | a second terminal opens stacked below        |

    # The desktop's preview is the right panel's Previews tab.
    @desktop
    Scenario: The preview shortcut shows and hides the preview
      Given the user is looking at a thread in the desktop app
      When the user presses mod+shift+j
      Then the preview is shown
      When the user presses mod+shift+j again
      Then the preview is hidden

    @backlog @desktop @priority-low
    Scenario: The preview shortcut in a browser says the preview needs the desktop app
      Given the user is looking at a thread in a browser
      When the user presses mod+shift+j
      Then the user is told "Preview is desktop-only"
      And the user is told to open HAL-C2 in the desktop app to use it

    # These need the in-app browser, which the desktop does not have yet.
    @backlog @desktop @priority-low
    Scenario Outline: Preview shortcuts act on the focused preview
      Given the preview has keyboard focus at 100% zoom
      When the user presses <key>
      Then <result>

      Examples:
        | key   | result                        |
        | mod+r | the page reloads              |
        | mod+l | the address can be typed into |
        | mod+= | the page zooms in one step    |
        | mod+- | the page zooms out one step   |
        | mod+0 | the page returns to 100% zoom |

    # These need the in-app browser, which the desktop does not have yet.
    @backlog @desktop @priority-low
    Scenario: Preview shortcuts do nothing outside the preview
      Given the composer has keyboard focus
      When the user presses mod+l
      Then the preview's address is not focused

    # Upstream #35189: on a new, unsent thread the right panel's shortcuts were taken and then dropped.
    @backlog @desktop
    Scenario Outline: Right panel shortcuts work in a new thread before its first message
      Given a new thread has no message yet and its right panel shows <tab>
      When the user presses <key> with the right panel focused
      Then <result>

      Examples:
        | tab        | key   | result                           |
        | Files      | mod+f | the file search takes the typing |
        | a web page | mod+r | the page reloads                 |
        | a web page | mod+l | the address can be typed into    |

    # Upstream #33987: regenerating a thread's title gained a command the user can bind.
    @backlog @desktop
    Scenario: Regenerating the thread's title can be bound to a key
      Given the user binds "mod+shift+t" to regenerating the thread's title
      When the user presses "mod+shift+t" in a thread
      Then the thread's title is regenerated

  Rule: Shortcuts move between threads

    Background:
      Given the time is "2026-09-23T10:00:00Z"
      And the desktop's MC "mc-a" serves the environment "env-a"
      And the MC has these threads:
        | id | project | title  | createdAt            |
        | t1 | p1      | First  | 2026-09-23T09:50:00Z |
        | t2 | p1      | Second | 2026-09-23T09:40:00Z |
        | t3 | p1      | Third  | 2026-09-23T09:30:00Z |
      And the MC has the project "p1" titled "proj-1"
      And the desktop shell is connected to its MC

    @desktop
    Scenario: The next and previous thread follow the sidebar
      Given the user opens "env-a:t1" from the sidebar
      When the user presses mod+shift+]
      Then the window shows "env-a:t2"
      When the user presses mod+shift+[
      Then the window shows "env-a:t1"

    @desktop
    Scenario: There is no thread past either end of the sidebar
      Given the user opens "env-a:t3" from the sidebar
      When the user presses mod+shift+]
      Then the window shows "env-a:t3"

    @desktop
    Scenario: A thread's number opens it
      Given the user opens "env-a:t1" from the sidebar
      When the user presses mod+3
      Then the window shows "env-a:t3"

    @desktop
    Scenario: The next thread reaches a thread on another machine of the cluster
      Given the MC is clustered with "mc-c", which serves "env-c"
      And "env-c" has the thread "t7" titled "Deploy" in "ops" on the branch "main"
      And the user opens "env-a:t3" from the sidebar
      When the user presses mod+shift+]
      Then the window shows "env-c:t7"
      When the user presses mod+shift+[
      Then the window shows "env-a:t3"

    @desktop
    Scenario: The new thread shortcut starts one in the project the window shows
      Given the user opens "env-a:t2" from the sidebar
      When the user presses mod+n
      Then the window shows a new draft in "proj-1"

    @desktop
    Scenario: Opening a thread after going back leaves nothing to go forward to
      Given the user opens "env-a:t1" from the sidebar
      And the user opens "env-a:t2" from the sidebar
      And the user presses mod+[
      And the user opens "env-a:t3" from the sidebar
      When the user presses mod+]
      Then the window shows "env-a:t3"

    @desktop
    Scenario: The back shortcut returns where the user came from
      Given the user opens "env-a:t1" from the sidebar
      And the user opens "env-a:t2" from the sidebar
      When the user presses mod+[
      Then the window shows "env-a:t1"

    # Upstream #23568: Mod+1..9 and Mod+Shift+[/] stopped switching threads when the sidebar was
    # collapsed in a narrow window.
    @backlog @desktop
    Scenario: Thread switching shortcuts still work when the sidebar is closed in a narrow window
      Given the window is narrow and the sidebar is closed
      When the user presses Mod+2 or Mod+Shift+]
      Then the app switches to the corresponding thread in the sidebar's order

  # mc/orchestration/runs.feature offers Force stop once the agent leaves the user's Stop
  # unanswered. Every way in to it acts only then, on the run that Stop went to. It kills the
  # agent's processes, so the desktop gives it no default key; the terminal's is ^X x and its
  # palette's "Force stop" (runs.feature's TUI steps).
  Rule: Force stop is reached from the keys and the menus

    Background:
      Given an MC with a project "demo" rooted at a git repository
      And thread "t1" exists in "demo" with provider "codex"

    @desktop
    Scenario: The Force stop command runs only while the agent leaves a Stop unanswered
      Given "t1" has a running turn whose provider does not answer
      And "thread.forceStop" has no shortcut
      When the user binds "thread.forceStop" to mod+alt+.
      And the user presses Stop
      And the user presses mod+alt+.
      Then "t1" is not force stopped
      When the agent leaves the Stop of "t1" unanswered
      And the user presses mod+alt+.
      Then the run of "t1" its Stop went to is force stopped

    @desktop
    Scenario: The Thread menu and the command palette offer Force stop only while the agent leaves a Stop unanswered
      Given "t1" has a running turn whose provider does not answer
      When the user presses Stop
      Then the menu bar's "thread.forceStop" cannot be chosen
      And the command palette does not list "Thread: Force Stop"
      When the agent leaves the Stop of "t1" unanswered
      Then the menu bar's "thread.forceStop" can be chosen
      When the user runs "Thread: Force Stop" from the palette
      Then the run of "t1" its Stop went to is force stopped

    @desktop @mobile
    Scenario: The thread's own menu offers Force stop only while the agent leaves a Stop unanswered
      Given "t1" has a running turn whose provider does not answer
      When the user presses Stop
      And the user opens the header's title menu at 40, 40
      Then the menu does not offer "force-stop"
      When the agent leaves the Stop of "t1" unanswered
      And the user opens the header's title menu at 40, 40
      Then the menu offers "force-stop"
      When the user chooses "force-stop" from the menu
      Then the run of "t1" its Stop went to is force stopped
