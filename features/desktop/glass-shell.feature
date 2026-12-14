# Sources:
#   packages/qml/HalC2/Bricks/GlassShell.qml (the Liquid Glass shell)
#   apps/desktop/qml/Main.qml (the built-in shell per platform)
#   apps/desktop/examples/glass (the example that is GlassShell)
#   Apple Human Interface Guidelines, "Materials", "Toolbars", "Sidebars" (macOS 26)
#   Proved today by apps/desktop/shell/tests/hub/glass_shell.rs; no Gherkin step loads a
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

  Scenario Outline: Other systems start in the default shell
    Given the desktop runs on <system> with no shell.qml of its own
    When the window opens
    Then it shows the default shell

    Examples:
      | system  |
      | Linux   |
      | Windows |

  Scenario: A theme that asks for the system's frame keeps the system's title bar
    Given the glass shell on macOS
    When the theme sets the window to not frameless
    Then the window shows the system's title bar with its title

  Scenario: Zooming keeps the sidebar toggle clear of the traffic lights
    Given the glass shell on macOS
    When the user zooms out twice
    Then the sidebar toggle still starts past the traffic lights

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

  Scenario: Reduce Motion stops the sidebar sliding
    Given the glass shell in a window narrower than 688 points
    And the user has turned on Reduce Motion
    When the user shows the sidebar
    Then it appears over the content without sliding

  Scenario: The thread's details open from the header
    Given the glass shell showing a thread
    When the user shows the thread details
    Then the thread's details and its related threads are shown beside the conversation

  Scenario: Files dropped on the conversation are attached
    Given the glass shell showing a thread
    When the user drops a file anywhere on the conversation
    Then the file is attached to the draft

  Scenario: A folder dropped outside the conversation opens as a project
    Given the glass shell
    When the user drops a folder on the window outside the conversation
    Then the folder opens as a project

  Scenario: The connection's opened status stays whole in a narrow window
    Given the glass shell in a window 760 points wide
    When calls to the MC are slow
    And the user opens the status chip
    Then all of its panel is shown, none of it cut off

  Scenario: The glass shell is still while idle
    Given the glass shell has settled
    Then it draws no frames until something changes
