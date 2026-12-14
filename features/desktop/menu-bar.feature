# Sources:
#   packages/qml/HalC2/Bricks/AppMenuBar.qml (the menus, loaded by ShellWindow for every shell)
#   apps/desktop/shell/src/controllers/keybindings.rs (Keybindings.menu: each command's key and where it runs)
#   apps/desktop/shell/src/theme.rs (theme.json's "window.menuBar", which puts the menus in the window)
#   apps/desktop/shell/tests/hub/shell_examples.rs (proves these headless; no features runner holds them yet, hence @backlog-desktop)
#   Shared domain: desktop/native-keybindings.feature owns who takes a key under focus.

Feature: The desktop has an app menu bar
  Every command the window's toolbars offer is also in the app's menus, with the key the keymap
  gives it. On macOS the menus are the system's menu bar; elsewhere a theme can put them in the
  window.

  Rule: The menu bar reaches every command

    @desktop @backlog-desktop
    Scenario: Everything the thread's header does is in the menus
      Given a thread is open in the built-in shell
      Then every action in the thread's header is also in the app's menus

    @desktop @backlog-desktop
    Scenario: Every menu item does something the app can do
      Given a thread is open in the built-in shell
      Then every menu item does something the app can do
      And an item is greyed out while what it does is not available

    @desktop @backlog-desktop
    Scenario: A menu item shows the key that runs its command
      Given the desktop runs on macOS
      When the user opens the View menu
      Then "Hide Sidebar" shows the key that toggles the sidebar
      And pressing that key toggles the sidebar once

  Rule: Off macOS the theme decides whether the menus show in the window

    @desktop @backlog-desktop
    Scenario: The menu bar shows in the window off macOS only when the theme asks
      Given the desktop runs on Linux
      And the theme sets "window.menuBar"
      Then the menus show above the window's content

    @desktop @backlog-desktop
    Scenario: Without the theme asking, no menus show in the window off macOS
      Given the desktop runs on Linux
      And the theme does not set "window.menuBar"
      Then no menus show in the window

    @desktop @backlog-desktop
    Scenario: The Edit menu in the window edits the field the user was typing in
      Given the desktop runs on Linux
      And the theme sets "window.menuBar"
      And the user has selected text in the composer
      When the user opens the Edit menu
      Then "Copy" is available
      And choosing it copies the composer's selection
