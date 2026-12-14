# Sources:
#   packages/qml/HalC2/Bricks/AppMenuBar.qml (the menus, loaded by ShellWindow for every shell)
#   apps/desktop/shell/src/controllers/keybindings.rs (Keybindings.menu: each command's key and where it runs)
#   apps/desktop/shell/tests/hub/shell_examples.rs (proves these headless; no features runner holds them yet, hence @backlog-desktop)
#   Shared domain: desktop/native-keybindings.feature owns who takes a key under focus.

Feature: The desktop has an app menu bar
  Every command the window's toolbars offer is also in the app's menus, with the key the keymap
  gives it. On macOS the menus are the system's menu bar; elsewhere a theme can put them in the
  window.

  Rule: The menu bar reaches every command

    @desktop @backlog-desktop
    Scenario: Every toolbar command is in the menu bar
      Given a thread is open in the built-in shell
      Then every button in the thread's header runs a command that a menu item also runs
      And every menu item runs a command the shell has

    @desktop @backlog-desktop
    Scenario: A menu item shows the key that runs its command
      Given the desktop runs on macOS
      When the user opens the View menu
      Then "Hide Sidebar" shows the key that toggles the sidebar
      And pressing that key toggles the sidebar once

    @desktop @backlog-desktop
    Scenario: The menu bar shows in the window off macOS only when the theme asks
      Given the desktop runs on Linux
      And the theme sets "window.menuBar"
      Then the menus show above the window's content
