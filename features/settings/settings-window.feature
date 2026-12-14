# Sources:
#   packages/qml/HalC2/Bricks/SettingsWindow.qml (the window, loaded by ShellWindow; macOS by default)
#   apps/desktop/shell/src/controllers/navigation.rs (settingsRoute: where settings show, the pane kept in the settingsPane preference)
#   apps/desktop/shell/tests/hub/shell_examples.rs and tests/hub/navigation.rs (prove these headless; no features runner holds them yet, hence @backlog-desktop)
#   Shared domain: settings/search-and-navigation.feature owns the sections and how they are reached.

Feature: Settings in a window of their own on macOS
  On a Mac, settings open in a separate window beside the thread window, as other Mac apps'
  settings do. Elsewhere, and on a Mac whose shell or user asks for it, they open in the window.

  Rule: The settings window opens and comes back

    @desktop @backlog-desktop
    Scenario: Settings opens in its own window on macOS
      Given a thread is open in the built-in shell on a Mac
      When the user presses ⌘,
      Then settings open in a window of their own, titled by the section shown
      And the thread window still shows the thread
      When the user presses ⌘, again
      Then the settings window comes to the front on the same section

    @desktop @backlog-desktop
    Scenario: Settings reopens on the pane it was left on
      Given the user closed the settings window on Connections
      When the user opens settings again, in this run or a later one
      Then the settings window shows Connections

    @desktop @backlog-desktop
    Scenario: Closing settings returns focus to the thread window
      Given the settings window is open
      When the user closes it, or presses Escape in it
      Then the thread window has the keyboard again
