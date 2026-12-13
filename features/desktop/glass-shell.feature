# Sources:
#   packages/qml/HalC2/Bricks/GlassShell.qml (the Liquid Glass shell)
#   apps/desktop-ljos/qml/Main.qml (the built-in shell per platform)
#   apps/desktop-ljos/examples/glass (the example that is GlassShell)
#   Apple Human Interface Guidelines, "Materials", "Toolbars", "Sidebars" (macOS 26)
#   Proved today by apps/desktop-ljos/shell/tests/hub/glass_shell.rs; no Gherkin step loads a
#   shell by name yet.

@desktop @backlog-desktop
Feature: The Liquid Glass shell
  On macOS the desktop starts in a shell shaped like a Mac app on macOS 26: the sidebar is the
  window's glass, the toolbar is glass buttons with no bar behind them, and the conversation,
  composer, terminal and inspector stay opaque. Elsewhere the built-in shell is unchanged, and
  the glass shell is the `glass` example.

  Scenario: The macOS build starts in the glass shell
    Given the desktop runs on macOS with no shell.qml of its own
    When the window opens
    Then it shows the Liquid Glass shell
    And on Linux and Windows the window shows the default shell

  Scenario: The toolbar is two groups of glass buttons
    Given the glass shell
    Then the sidebar toggle, Back and Forward sit together after the traffic lights
    And the inspector toggle sits at the trailing end, with Stop beside it while a turn runs
    And the toolbar has no settings button and no bar behind it

  Scenario: The traffic lights share the toolbar's line
    Given the glass shell on macOS
    Then the window's title bar is a toolbar's height, its traffic lights centred in the band
    And the sidebar toggle starts past the traffic lights by the width AppKit gives them

  Scenario: The inspector's tabs share the toolbar's line
    Given the glass shell with the inspector open
    Then the inspector's tabs sit in the toolbar band, level with the sidebar toggle and the content's buttons

  Scenario: The connection's status sits apart from the toolbar's actions
    Given the glass shell
    When calls to the MC are slow
    Then the status chip sits in the toolbar band, beside the trailing group
    And the header's buttons end before it, none of them under it

  Scenario: Reduce Transparency draws the shell solid
    Given the glass shell
    When the user turns on Reduce Transparency
    Then the sidebar is drawn in its own colour, fully opaque
    And the toolbar buttons are flat

  Scenario: Increase Contrast draws the separators at full strength
    Given the glass shell
    When the user turns on Increase Contrast
    Then the sidebar's and inspector's separators use the strong border colour

  Scenario: A narrow window puts the sidebar over the content
    Given the glass shell in a window narrower than 688 points
    When the user shows the sidebar
    Then it slides in over the content as a glass sheet with a scrim behind it
    And with Reduce Motion on it appears without sliding

  Scenario: The glass shell is still while idle
    Given the glass shell has settled
    Then it draws no frames until something changes
