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
