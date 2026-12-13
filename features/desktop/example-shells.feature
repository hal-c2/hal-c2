# Sources:
#   apps/desktop-ljos/examples (the example shells a user copies to ~/.config/hal-c2/shell)
#   apps/desktop-ljos/shell/tests/hub/shell_examples.rs (proves these headless; no features runner holds them yet, hence @backlog-desktop)
#   Shared domain: navigation/appearance.feature has the default shell's motion; desktop/user-shell.feature how a shell file is loaded.

Feature: The example shells behave as the built-in one does
  The example shells (minimal, terminal, dashboard, folders, glass) are starting points a user
  copies and edits. Each honours what the system asks for as the built-in shell does, and sits
  still while nothing changes.

  Rule: The example shells honour reduced motion

    @desktop @backlog-desktop
    Scenario Outline: An example shell's panels snap under reduced motion
      Given the window is drawn by the <shell> example shell
      And the operating system asks for reduced motion
      When the user toggles the sidebar
      Then the sidebar appears without animation

      Examples:
        | shell     |
        | minimal   |
        | terminal  |
        | dashboard |

    @desktop @backlog-desktop
    Scenario: The dashboard's drawer snaps under reduced motion
      Given the window is drawn by the dashboard example shell
      And the operating system asks for reduced motion
      When the user opens the drawer
      Then the drawer is shown at once, its cards in place

  Rule: An example shell sits still while nothing changes

    # The cat plays once as the drawer opens, then rests on its last frame; a click plays it again.
    @desktop @backlog-desktop
    Scenario: The dashboard's drawer paints nothing once it has settled
      Given the window is drawn by the dashboard example shell
      When the user opens the drawer
      And the cards have risen and the cat has played
      Then nothing in the window moves for as long as nothing changes
      And the clock wakes only when its minute turns

    @desktop @backlog-desktop
    Scenario: The dashboard's cards rise the first time only
      Given the user opened the dashboard's drawer and closed it again
      When the user opens the drawer again
      Then the cards are already in place

    @desktop @backlog-desktop
    Scenario: The dashboard's cat shows its still frame under reduced motion
      Given the operating system asks for reduced motion
      When the user opens the dashboard's drawer
      Then the cat shows its last frame and does not play

    @desktop @backlog-desktop
    Scenario: The dashboard keeps no clock while it cannot be seen
      Given the dashboard's drawer is open
      When the window is hidden or minimized
      Then the clock stops
      And when the window shows again the clock has caught up

  Rule: On macOS an example shell keeps the system's window buttons

    # The window's own traffic lights sit in the shell's top band; WindowControls draws none there.
    @desktop @backlog-desktop
    Scenario Outline: An example shell on macOS shows the system's traffic lights in its band
      Given the desktop runs on macOS
      When the window is drawn by the <shell> example shell
      Then the system's traffic lights sit in the shell's top band, clear of its text
      And no drawn window buttons are shown

      Examples:
        | shell     |
        | terminal  |
        | dashboard |

    # The minimal shell asks macOS for a plain framed window: its own title bar, at the bottom,
    # is for the other platforms' frameless windows and stays hidden here.
    @desktop @backlog-desktop
    Scenario: The minimal shell on macOS keeps the system's title bar
      Given the desktop runs on macOS
      When the window is drawn by the minimal example shell
      Then the system's title bar shows the traffic lights and the window's title
      And the shell's own title bar is not shown
      And no drawn window buttons are shown

  Rule: The terminal example's status line reads out

    @desktop @backlog-desktop
    Scenario: The terminal example's status line is read as words
      Given the window is drawn by the terminal example shell
      And the thread's checkout is on "main" with 3 changed files, 2 commits ahead
      When a screen reader reads the status line
      Then it reads "Branch main, 3 changes, 2 ahead"
      And the line shows "*3" and "↑2" beside the branch, not only its colour
      And the clock is read as hours and minutes, once

    @desktop @backlog-desktop
    Scenario: The terminal example's rules are drawn in full under increased contrast
      Given the window is drawn by the terminal example shell
      When the operating system asks for more contrast
      Then the rules between the bands are drawn at full opacity

    @desktop @backlog-desktop
    Scenario: The terminal example keeps no clock while it cannot be seen
      Given the terminal example shell shows its clock
      When the window is hidden or minimized
      Then the clock stops
