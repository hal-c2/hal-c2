# Sources:
#   packages/qml/HalC2/Bricks/GlassShell.qml (the Liquid Glass shell)
#   apps/desktop/qml/Main.ljos (the built-in shell per platform)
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

  Scenario: Zooming out keeps the toolbar's actions clear of the window's controls
    Given the glass shell on macOS
    When the user zooms out twice
    Then the window's controls and every toolbar action can still be used, none covering another

  Scenario: The toolbar offers the window's actions
    Given the glass shell
    Then the user can show or hide the sidebar, go back and forward, and show or hide the inspector from the toolbar
    And while a turn runs the user can stop it from the toolbar
    And settings are not among the toolbar's actions
    And what scrolls under the toolbar fades out rather than ending at a bar

  Scenario: The window's controls share the toolbar
    Given the glass shell on macOS
    Then the window has no title bar above the toolbar
    And the window's controls cover none of the toolbar's actions

  Scenario: The open inspector spends no row on its tabs
    Given the glass shell with the inspector open
    Then the inspector's tabs can be chosen from the toolbar, beside the thread's actions
    And the inspector's content starts under the toolbar

  Scenario: The connection's status leaves the toolbar's actions usable
    Given the glass shell
    When calls to the MC are slow
    Then the toolbar says that calls are slow
    And every one of the thread's actions can still be used, none covered by the status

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

  Scenario Outline: Files dropped on a thread's stage are not attached
    Given the glass shell showing a thread with its stage <placement>
    When the user drops a file on the stage
    Then nothing is attached to the draft

    Examples:
      | placement                  |
      | beside the conversation    |
      | over the put-away timeline |

  Scenario Outline: Files dropped on the composer beside a thread's stage are attached
    Given the glass shell showing a thread with its stage <placement>
    When the user drops a file on the composer
    Then the file is attached to the draft

    Examples:
      | placement                  |
      | beside the conversation    |
      | over the put-away timeline |

  Scenario: A folder dropped outside the conversation opens as a project
    Given the glass shell
    When the user drops a folder on the window outside the conversation
    Then the folder opens as a project

  Scenario: The connection's opened status stays whole in a narrow window
    Given the glass shell in a window 760 points wide
    When calls to the MC are slow
    And the user opens the status chip
    Then all of its panel is shown, none of it cut off

  Scenario: The folder explorer opens beside the thread
    Given the glass shell showing a thread
    When the user runs "Manage folders" from the command palette
    Then the folder explorer is shown beside the conversation, under the toolbar
    When the user runs "Manage folders" again
    Then the folder explorer is gone and the conversation takes its place

  Scenario: A floated device stays over the content while the inspector is closed
    Given the glass shell with a device floated out of the inspector
    Then the device floats in the content's corner
    When the user opens the inspector
    Then the floating device is gone

  Scenario: A plugin's status shows in the toolbar
    Given the glass shell
    When an MC plugin contributes to the status bar
    Then its status is shown whole in the toolbar
    And every one of the thread's actions can still be used, none covered by it
    When the plugin's contribution goes away
    Then no plugin status is shown

  Scenario: A long computer name leaves a plugin's status whole
    Given the glass shell in a window 760 points wide
    And an MC plugin contributes to the status bar
    When the thread's computer, which has a long name, goes offline
    Then the plugin's status is still shown whole
    And the connection's status shortens the computer's name, its tooltip naming it whole

  Scenario: A tall stack of notifications scrolls inside the window
    Given the glass shell in a window 400 points tall
    And more notifications than fit under the toolbar
    When the user expands the notifications
    Then the stack ends inside the window
    And the user can scroll to the oldest notification

  Scenario: Escape puts the sidebar away and leaves a hidden inspector open
    Given the glass shell in a window narrower than 688 points
    And the inspector is open for a thread a plugin's page is hiding
    When the user shows the sidebar
    And the user presses Escape
    Then the sidebar is put away
    And the inspector is still open when the user goes back to the thread

  Scenario: A thread's stage shows beside the conversation
    Given the glass shell showing a thread
    When the thread opens a tab on its stage
    Then the stage is shown beside the conversation, the composer staying with the conversation
    When the user starts a new draft
    Then the stage is gone

  Scenario: A user shell's toolbar shows in the glass shell
    Given a shell.qml built on the glass shell with its own toolbar
    Then the user shell's toolbar is shown whole
    And it covers none of the glass shell's toolbar actions or the conversation

  Scenario: A user shell's navigation panel shows in the glass shell
    Given a shell.qml built on the glass shell with its own navigation panel
    Then the navigation panel is shown with the thread list in a wide window
    When the window is narrowed
    Then the navigation panel is still shown with the thread list, neither covering the other

  Scenario: The glass shell is still while idle
    Given the glass shell has settled
    Then it draws no frames until something changes
