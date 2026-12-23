# Sources:
#   apps/desktop/examples (the example shells a user copies to ~/.config/hal-c2/shell)
#   apps/desktop/shell/tests/hub/shell_examples.rs (proves these headless; no features runner holds them yet, hence @backlog-desktop)
#   Shared domain: navigation/appearance.feature has the default shell's motion; desktop/user-shell.feature how a shell file is loaded.

Feature: The example shells behave as the built-in one does
  The example shells (minimal, terminal, dashboard, folders, glass) are starting points a user
  copies and edits. Each honours what the system asks for as the built-in shell does, and sits
  still while nothing changes.

  Rule: Every example shell says how the agents are doing

    # In an area the shell already has: the terminal's status line, the dashboard's brand pill,
    # the glass shell's title band, the minimal shell's title bar, the folder explorer's heading.
    # A count of nought is not shown, so a window at rest shows none. A thread that waits
    # on its background work counts as working, as in the sidebar's Working section.
    @desktop @backlog-desktop
    Scenario Outline: The <shell> example shell counts who works, who needs the user and who failed
      Given the window is drawn by the <shell> example shell
      And 3 threads work, 1 waits on its background work, 2 need the user and 1 failed, over 3 projects
      Then the shell shows the three counts once, each with an icon or a word besides its colour
      And a screen reader reads "4 agents working", "2 agents need you" and "1 agent failed"

      Examples:
        | shell     |
        | dashboard |
        | folders   |
        | glass     |
        | minimal   |
        | terminal  |

    @desktop @backlog-desktop
    Scenario: The count of who needs the user goes to them, one after the other
      Given an example shell shows that 2 threads need the user
      When the user presses the count
      Then the thread that has waited longest opens
      And pressing it again opens the other one

  Rule: The example shells move only for a reason

    @desktop @backlog-desktop
    Scenario: The dashboard's sidebar snaps under reduced motion
      Given the window is drawn by the dashboard example shell
      And the operating system asks for reduced motion
      When the user toggles the sidebar
      Then the sidebar appears without animation

    @desktop @backlog-desktop
    Scenario Outline: The <shell> example shell's sidebar opens and closes at once
      Given the window is drawn by the <shell> example shell
      When the user toggles the sidebar
      Then the sidebar appears without animation, whatever the operating system asks for

      Examples:
        | shell    |
        | minimal  |
        | terminal |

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

  Rule: The dashboard says which project and which agent

    @desktop @backlog-desktop
    Scenario: A project on the dashboard's rail wears its most urgent state
      Given the window is drawn by the dashboard example shell
      And a thread of the project "hal-c2" needs an approval
      Then the project's button on the rail shows a shield
      And a screen reader reads "hal-c2, Needs approval"

    @desktop @backlog-desktop
    Scenario: The arrow keys go along the dashboard's rail
      Given the keyboard is on a button of the dashboard's rail
      When the user presses the down arrow
      Then the next button of the rail has the keyboard

    @desktop @backlog-desktop
    Scenario: The dashboard's cat says who needs the user
      Given the dashboard's drawer is open
      And 2 threads need the user
      Then the cat's card reads "2 agents need you"
      When the user presses "Go to it"
      Then the thread that has waited longest opens and the drawer closes

    @desktop @backlog-desktop
    Scenario: The dashboard's cat offers no way to the thread that is open
      Given the dashboard's drawer is open
      And the open thread is the only one that needs the user
      And another thread failed
      Then the cat's card reads "1 agent needs you" with no button under it
      When no thread needs the user any more
      And the user presses "See what failed"
      Then the failed thread opens and the drawer closes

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

    # The minimal shell's own title bar is at the top, and on macOS it is the system title bar's
    # height, drawn under it: the traffic lights sit at its left, the window's title at its centre.
    @desktop @backlog-desktop
    Scenario: The minimal shell on macOS draws its title bar under the system's
      Given the desktop runs on macOS
      When the window is drawn by the minimal example shell
      Then the shell's title bar is at the top, as tall as the system's title bar
      And the traffic lights and the window's title share its centre line
      And no drawn window buttons are shown

    # The built-in shell and the folders example reach under macOS's title bar: the strips along
    # the top are the title band, the window's drag handle, and the one under the traffic lights
    # starts clear of them.
    @desktop @backlog-desktop
    Scenario Outline: The <shell> shell on macOS keeps its controls clear of the traffic lights
      Given the desktop runs on macOS
      When the window is drawn by the <shell> shell
      Then the band at the top of the window drags the window
      And its first control starts to the right of the traffic lights

      Examples:
        | shell            |
        | built-in         |
        | folders example  |

  Rule: The folders example says what it browses

    @desktop @backlog-desktop
    Scenario: The folders example is headed by the folder it browses
      Given the window is drawn by the folders example shell
      When the explorer browses "/home/ada/dev/hal-c2"
      Then the explorer's heading reads "hal-c2", with "~/dev/hal-c2" as its tooltip
      And the line below it reads "~/dev"
      And the window's title begins "~/dev/hal-c2"

    @desktop @backlog-desktop
    Scenario: The folders example says how to choose a folder when none is open
      Given the window is drawn by the folders example shell
      And the environment has no local projects
      Then the explorer shows "No folder open" and a "Choose Folder…" button

    @desktop @backlog-desktop
    Scenario: The folders example starts where the projects lie side by side
      Given the window is drawn by the folders example shell
      And the projects "hal-c2" and "garden-notes" are both in "~/Code"
      Then the explorer browses "~/Code"

    @desktop @backlog-desktop
    Scenario: A project's folder says what its threads are at
      Given the folders example browses the folder that holds the project "hal-c2"
      And a thread of the project needs an approval
      Then the folder's row reads "Needs approval" beside a shield

  Rule: The terminal example's status line reads out

    @desktop @backlog-desktop
    Scenario: The terminal example's prompt takes the colour of what is going on
      Given the window is drawn by the terminal example shell
      Then its prompt mark is red when a thread failed, yellow when one needs the user, and else green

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
