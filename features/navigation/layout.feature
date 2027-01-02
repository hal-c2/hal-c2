# Sources:
#   https://github.com/pingdotgg/t3code/pull/29520
#   https://github.com/pingdotgg/t3code/pull/38789
#   https://github.com/pingdotgg/t3code/pull/30503
#   https://github.com/pingdotgg/t3code/pull/35255
#   https://github.com/pingdotgg/t3code/pull/26904
#   https://github.com/pingdotgg/t3code/pull/24202
#   https://github.com/pingdotgg/t3code/pull/26859
#   https://github.com/pingdotgg/t3code/pull/21508
#   https://github.com/pingdotgg/t3code/pull/24847
#   https://github.com/pingdotgg/t3code/pull/26058
#   https://github.com/pingdotgg/t3code/pull/22898
#   https://github.com/pingdotgg/t3code/pull/18860
#   https://github.com/pingdotgg/t3code/pull/18849
#   https://github.com/pingdotgg/t3code/pull/17327
#   https://github.com/pingdotgg/t3code/pull/17730
#   https://github.com/pingdotgg/t3code/pull/25389
#   https://github.com/pingdotgg/t3code/pull/27892
#   packages/qml/HalC2/Bricks/DefaultShell.qml
#   packages/qml/HalC2/Bricks/Sidebar.qml (the More menu)
#   packages/qml/HalC2/Bricks/ShellWindow.qml (sidebarCollapsed, settingsActive)
#   apps/desktop-qt/src/native/LayoutController.cpp (sidebar.toggle, remembered on the device)
#   packages/qml/HalC2/Bricks/Workspace.qml (header strip: run action, open in editor, git actions)
#   apps/desktop-qt/src/native/WorkspaceController.cpp (workspace.runScript, workspace.openInEditor)
#   packages/qml/HalC2/Bricks/RightPanel.qml
#   packages/qml/HalC2/Bricks/ThreadDetailsPanel.qml (threadPanel.toggle)
#   apps/desktop-qt/src/native/RightPanelController.cpp (tabs, open, canAdd; the Pull requests and Previews tabs;
#     rightPanel.toggleMaximized opens the tab in the centre, desktop/stage.feature)
#   apps/desktop-qt/tests/native/features/PanelSteps.cpp
#   apps/desktop-qt/tests/native/features/HeaderSteps.cpp (the header brick laid out offscreen)
#   apps/desktop-qt/tests/native/features/TerminalSteps.cpp (terminal drawer, right panel terminal tabs)
#   packages/qml/HalC2/Bricks/TerminalPanel.qml
#   apps/desktop-qt/src/native/TerminalController.cpp (terminal.toggle, panel groups)
#   apps/desktop-qt/tests/tst_Workspace.qml
#   apps/desktop-qt/tests/tst_RightPanel.qml (native bodies kept while hidden)
#   apps/desktop-qt/tests/native/tst_ShellExamples.cpp, tst_ShellRuntime.cpp (DefaultShell, user shells)
#   apps/desktop-qt/tests/native/features/LayoutSteps.cpp
#   apps/web/src/components/AppSidebarLayout.tsx (sidebar width)
#   apps/web/src/components/threadSidebarWidth.ts
#   apps/web/src/components/preview/RightPanelResizeHandle.tsx
#   apps/web/src/hooks/useResizableWidth.ts, usePreviewPanelInlineSize.ts (limits, one width per thread)
#   apps/web/src/components/ui/sidebar.tsx, apps/web/src/hooks/useResizeDrag.ts (a click on the edge
#     is not a resize, a drag ends when the window loses focus, no resize-driven drawer in the shell)
#   apps/web/src/components/RightPanelTabs.tsx
#   apps/web/src/components/RightPanelSheet.tsx (the right panel over the thread on a narrow window)
#   apps/web/src/rightPanelStore.ts (closing several tabs, saved panels, floating thread details)
#   apps/web/src/rightPanelLayout.ts (thread details beside or over the conversation)
#   apps/web/src/components/chat/PanelLayoutControls.tsx
#   packages/contracts/src/keybindings.ts (sidebar.toggle, rightPanel.toggle, rightPanel.close,
#   rightPanel.toggleMaximized, threadPanel.toggle, terminal.toggle)
#   docs/internals/desktop-qt.md (ricing contract, bricks)
#   https://github.com/pingdotgg/t3code/pull/30882
#   https://github.com/pingdotgg/t3code/pull/36085

Feature: Layout: sidebar, header, right panel and drawer
  The window is a thread list beside the thread, with a header above it, a terminal drawer
  below it and a right panel of tabs. Each part can be shown, hidden and sized.

  Background:
    Given the user is looking at a thread

  Rule: Sidebar

    @desktop
    Scenario: Hiding the sidebar
      Given the sidebar is shown
      When the user toggles the sidebar
      Then the sidebar is hidden

    @desktop
    Scenario: Showing the sidebar again from the header
      Given the sidebar is hidden
      When the user asks to show the sidebar
      Then the sidebar is shown

    @desktop
    Scenario: The sidebar shortcut hides and shows the sidebar
      Given the sidebar is shown
      When the user presses the sidebar shortcut
      Then the sidebar is hidden
      When the user presses the sidebar shortcut
      Then the sidebar is shown

    # Upstream #24202: upstream's sidebar saved its collapsed state but never read it back.
    @desktop
    Scenario: A hidden sidebar stays hidden after a restart
      Given the sidebar is hidden
      When the desktop quits and starts again
      Then the sidebar is hidden

    @desktop
    Scenario: Settings replace the thread list with the settings sections
      When the user opens settings
      Then the thread list is hidden
      And the settings sections are shown in its place

    # Upstream #24847: the settings sections moved out of the sidebar into the settings dialog.
    # Replaces the scenario above once desktop carries it.
    @backlog @desktop
    Scenario: Settings keep their sections beside their pages, leaving the thread list
      When the user opens settings
      Then the thread list stays as it was
      And the settings sections are shown beside the settings page

    # #2467: the sidebar's top "More" menu holds the footer's buttons too, as a
    # Mac source list keeps its actions in the toolbar.
    @desktop
    Scenario: The sidebar's More menu holds the app's pages and settings
      When the user opens the sidebar's More menu
      Then it offers Space, Flows, Pull requests, Usage, Add project and Settings
      And the More menu offers the desktop update while one is shown

    # On every platform: settings are also in macOS's app menu, but the app's
    # pages have no other one-click way in.
    @desktop
    Scenario: The sidebar's footer keeps settings and the app's pages
      When the user looks at the sidebar's footer
      Then its footer offers Settings, Pull requests, Usage, Space and Flows
      When the user opens settings from the sidebar
      Then settings open

    @desktop
    Scenario: The sidebar snaps rather than animating its width
      When the user toggles the sidebar
      Then the thread view is resized once, not on every frame

    @desktop
    Scenario: Resizing the sidebar is remembered
      When the user drags the sidebar to a new width
      And the user restarts the app
      Then the sidebar has the width the user chose

    @desktop
    Scenario: The sidebar cannot be narrower than its minimum or wider than the window allows
      When the user drags the sidebar narrower than its minimum
      Then the sidebar stops at its minimum width
      When the window becomes narrower than the sidebar allows
      Then the sidebar shrinks to fit

    # Upstream #29520: a window that started narrow kept the sidebar narrow after it was widened.
    @desktop @backlog @priority-low
    Scenario Outline: A sidebar shrunk by a narrow start gets its own width back
      Given the user <earlier>
      And the app starts in a window too narrow for that width
      When the user makes the window wide
      Then the sidebar is <width> wide

      Examples:
        | earlier                                 | width                  |
        | made the sidebar 350 wide               | 350                    |
        | never changed the sidebar's width       | its default width      |

    # The web's off-canvas sidebar (AppSidebarLayout.tsx), kept as a rail of icons beside the
    # thread whose expand button is the way back to the full list: opening it over the thread is
    # not remembered, so a window with room again has the sidebar it had.
    @desktop
    Scenario: A window too narrow for the sidebar and the thread shows the sidebar over the thread
      Given the sidebar is shown
      When the window becomes too narrow for the sidebar beside the thread
      Then the sidebar is a rail of icons beside the thread
      When the user asks to show the sidebar
      Then the sidebar opens over the thread at its minimum width
      When the user hides the thread list
      Then the sidebar is a rail of icons beside the thread
      When the window becomes wide again
      Then the sidebar is back beside the thread

    @desktop
    Scenario: A hidden sidebar stays hidden in a narrow window
      Given the sidebar is hidden
      When the window becomes too narrow for the sidebar beside the thread
      Then the sidebar is hidden
      When the user asks to show the sidebar
      Then the sidebar opens over the thread at its minimum width
      When the window becomes wide again
      Then the sidebar is hidden

    # Upstream #18849: Tab could focus and Enter activate controls of a collapsed sidebar; hiding
    # it moves focus to the control that shows it again.
    @backlog @desktop
    Scenario: The keyboard does not reach a hidden sidebar
      Given a control in the sidebar has the keyboard focus
      When the user hides the sidebar
      Then the focus moves to the control that shows the sidebar
      And moving the focus with Tab never lands in the hidden sidebar
      When the user shows the sidebar again
      Then its controls can be reached with Tab

    # Two-line rows need the room; a narrower window keeps one line a thread, and one too narrow
    # for the list beside the thread keeps only the rail.
    @desktop
    Scenario Outline: The sidebar's rows follow the window's width
      Given the sidebar is shown
      When the window is <width> wide
      Then the sidebar draws <rows>

      Examples:
        | width | rows            |
        | 1280  | two-line rows   |
        | 1100  | two-line rows   |
        | 1000  | one-line rows   |
        | 860   | one-line rows   |
        | 800   | a rail of icons |

    # A monospace face sets fewer characters in the same width: 296 lets a resting row show 24
    # characters of its title before it elides.
    @desktop
    Scenario: A monospace interface font widens the sidebar
      When the interface font is monospaced
      Then the sidebar is 296 wide
      When the interface font is proportional
      Then the sidebar is 256 wide

    @desktop
    Scenario: Resetting the sidebar width
      Given the user resized the sidebar
      When the user resets the sidebar width
      Then the sidebar returns to its default width

    @desktop @priority-low
    Scenario: Clicking the sidebar's edge without dragging leaves it as it is
      Given the sidebar is open at a width the user chose
      When the user clicks the sidebar's edge without moving
      Then the sidebar keeps its width
      And the sidebar stays open

    @desktop @priority-low
    Scenario: Releasing a drag on the sidebar's edge is not also a click
      When the user drags the sidebar's edge and lets go
      Then the sidebar has the width where it was released
      And nothing else is activated by the release

    @backlog @desktop @priority-low
    Scenario Outline: A resize in progress ends where it is when the window loses focus
      Given the user is dragging the <edge>
      When the window loses focus
      Then the <edge> keeps the width it had at that moment
      And that width is remembered

      Examples:
        | edge               |
        | sidebar's edge     |
        | right panel's edge |

    @desktop
    Scenario: Resizing the window does not hide or show the sidebar
      Given the sidebar is open
      When the user makes the window narrow and then wide again
      Then the sidebar is still open
      Given the sidebar is hidden
      When the user makes the window wide
      Then the sidebar is still hidden

  Rule: Header

    @desktop
    Scenario: The header names the project and thread
      Then the header shows the project name and the thread title

    # The web never says "No thread": with no thread open it lands on a draft, and its header
    # belongs to the thread. The desktop now lands on a draft like the web
    # (navigation/landing.feature, navigation/header.feature: Leaving the thread lands on a new
    # draft in the most recent project).
    @dropped @desktop
    Scenario: The header says when there is no thread
      Given no thread is open
      Then the header says "No thread"

    @desktop
    Scenario: Choosing the project in the header starts a new thread there
      When the user chooses the project name in the header
      Then a new thread starts in that project

    @desktop
    Scenario: The thread title uses the room it has
      Given a long thread title
      When the window is wide
      Then the whole title is shown
      When the header is narrow
      Then the title is shortened with an ellipsis
      And the start of the title still shows

    # Proved by tst_Workspace.qml (test_tightHeaderKeepsTheTitleReadable), not yet by a step (hal-c2/hal-c2#213).
    @desktop @backlog-desktop @priority-low
    Scenario: The full thread title is a hover away
      Given a shortened thread title
      When the user hovers it
      Then the whole title is shown
      And a shortened project name shows whole on hover too

    # Upstream #30503: the project's name is whole whenever the header has room for it, not capped at a fixed width.
    # The header gives up what the git action and the panel toggles need, in
    # one order: the project segment of the breadcrumb, whole; then the
    # labels; then the run and open pills, which fold into one menu (the
    # thread details offer them too). None of them cuts the thread title
    # short: a title that needs the room takes it first.
    @desktop
    Scenario: The header gives up its project, labels, then pills, only when they do not fit
      Given the thread's project has the actions "Dev" and "Test"
      And the environment has the editors "Zed" and "VS Code"
      When the header is as wide as a 900 pixel window leaves it
      Then the header actions show with their labels
      Given a long thread title
      When the header is as wide as a 900 pixel window leaves it
      Then the header leaves the project's name out
      And the header actions show without their labels
      And the start of the title still shows
      When the window is wide
      Then the header shows the project's name
      And the header actions show with their labels
      When the header has no room for its actions' labels
      Then the header actions show without their labels
      When the header has no room for its actions as icons
      Then the header's "More actions" menu runs "Dev" and opens in "Zed"

    # Sources: hal-c2/hal-c2#1017.
    @desktop
    Scenario: A header too narrow for its toggles folds the thread details into its menu
      Given the thread's project has the actions "Dev" and "Test"
      And the environment has the editors "Zed" and "VS Code"
      When the header is as wide as a 412 pixel window leaves it
      Then nothing in the header runs under the window buttons
      And the header's "More actions" menu offers the thread details

    # Sources: hal-c2/hal-c2#1015.
    @desktop
    Scenario: The thread details header sits below the window buttons that cover its corner
      Given the window buttons cover the top right corner of the thread details panel
      Then the thread details header and its close button are below the window buttons

    # Sources: packages/qml/HalC2/Bricks/Workspace.qml (tight, narrow), hal-c2/hal-c2#213.
    # Not yet proved by a step; the scenario above proves the strip's end stays
    # clear of the window buttons.
    @desktop @backlog-desktop
    Scenario: A tight header never overlaps
      Given the thread's project has an action and an editor to open it in
      When the header has no room for its actions as icons
      Then the breadcrumb, the git action and the panel toggles do not overlap
      And nothing of the header is drawn over the panel beside it
      When the header has room again
      Then the run and open actions are back

    # Sources: hal-c2/hal-c2#2781, hal-c2/hal-c2#2800.
    @desktop
    Scenario: The header's "More actions" button shows only with something in its menu
      Given the thread's project has no actions
      And the environment has no editors
      And the window has nowhere to show a terminal
      When the header has no room for its toggles
      Then the header has no "More actions" button
      When the window can show a terminal again
      Then the header's "More actions" menu offers the terminal

    @desktop
    Scenario: The header runs the project's action the user ran last
      Given the thread's project has the actions "Dev" and "Test"
      And the user last ran "Test"
      When the user runs the action offered in the header
      Then "Test" runs for the thread's workspace

    @desktop
    Scenario: The header runs any of the project's actions
      Given the thread's project has the actions "Dev" and "Test"
      When the user picks "Dev" from the header's actions
      Then "Dev" runs for the thread's workspace

    @desktop
    Scenario: The header offers no action to run when the project has none
      Given the thread's project has no actions
      Then the header offers no action to run

    @desktop
    Scenario: The header opens the thread's workspace in the preferred editor
      Given the user has picked "VS Code" as their preferred editor
      When the user opens the thread's workspace from the header
      Then "VS Code" opens the thread's workspace folder

    @desktop
    Scenario: The header opens the thread's workspace in another editor
      Given the environment has the editors "VS Code" and "Zed"
      When the user opens the thread's workspace in "Zed" from the header
      Then "Zed" opens the thread's workspace folder
      And "Zed" becomes the preferred editor

    @desktop
    Scenario: The header prefers the host's default editor until the user picks another
      Given the environment has the editors "Zed" and "Default Editor"
      Then the header lists the editors "Default Editor" and "Zed"
      And "Default Editor" is the editor offered first
      When the user opens the thread's workspace from the header
      Then "Default Editor" opens the thread's workspace folder

    @desktop
    Scenario: The header offers no editor when the environment has none
      Given the environment has no editors
      Then the header does not offer to open the workspace in an editor

    @desktop
    Scenario: The thread's git actions are in the header
      When the user opens the git actions from the header
      Then the thread's git actions are offered

  Rule: Right panel

    @desktop
    Scenario: Opening and closing the right panel
      Given the right panel is closed
      When the user toggles the right panel
      Then the right panel is open
      When the user toggles the right panel
      Then the right panel is closed

    @desktop
    Scenario: Switching between right panel tabs
      Given the right panel has "Diff" and "Files" tabs
      When the user switches to "Files"
      Then the "Files" tab is active

    @desktop
    Scenario: Closing a right panel tab
      Given the right panel has "Diff" and "Files" tabs
      When the user closes the "Diff" tab
      Then only the "Files" tab remains

    @desktop
    Scenario Outline: Adding a tab to the right panel
      Given the thread can show <kind>
      When the user adds a <kind> tab to the right panel
      Then a <kind> tab opens in the right panel

      Examples:
        | kind         |
        | diff         |
        | files        |
        | agents       |
        | terminal     |
        | pull request |
        | previews     |

    @desktop
    Scenario: A tab kind that the thread cannot show is not offered
      Given the thread has no pull request
      When the user looks at what can be added to the right panel
      Then pull request cannot be added
      And the Add menu says "This thread's branch has no pull request yet." for pull request

    # Upstream #21508: the launcher's letters compared only the typed character, so Cyrillic, Greek
    # and other non-Latin layouts could not use them.
    @backlog @desktop @priority-low
    Scenario Outline: An empty right panel opens a tab from its letter's key on any layout
      Given the right panel is open with no tabs
      And the user's keyboard layout is <layout>
      When the user presses the key where QWERTY has "t"
      Then a terminal tab opens in the right panel
      And nothing is typed into the composer

      Examples:
        | layout    |
        | US        |
        | Ukrainian |
        | Greek     |

    # Upstream #21508: a key that types its own Latin letter or symbol keeps typing it.
    @backlog @desktop @priority-low
    Scenario: A key that types a Latin letter of its own does not open a tab from another letter
      Given the right panel is open with no tabs
      And the user's keyboard layout types "è" on the key where QWERTY has "t"
      When the user presses that key
      Then no terminal tab opens

    @desktop @priority-low
    Scenario: The right panel is set apart from the thread by a border
      Given the right panel is open
      Then a 1 px border in the theme's border colour marks its leading edge

    @desktop @priority-low
    Scenario: Tabs that do not fit scroll and keep the active one in view
      Given the right panel has more tabs than fit
      When the user adds a Device tab
      Then the Device tab and its close button are in view
      And scroll buttons are offered

    @desktop
    Scenario: Right panel contents survive closing the panel
      Given a terminal tab in the right panel has output
      When the user closes the right panel and opens it again
      Then the terminal tab still has its output

    @desktop
    Scenario: Right panel contents survive a visit to settings
      Given the right panel shows a scrolled diff
      When the user opens settings and comes back
      Then the diff is at the same scroll position

    @desktop
    Scenario: A hidden right panel does no work
      When the user closes the right panel
      Then the right panel stops updating until it is opened again

    @desktop
    Scenario: Resizing the right panel
      Given the right panel is open
      When the user drags the right panel's edge
      Then the right panel takes the new width

    @backlog @desktop
    Scenario: The right panel keeps within its limits
      Given the right panel is open
      When the user drags the right panel's edge far to the left or far to the right
      Then the right panel is never narrower than 360 pixels
      And it is never wider than 70 percent of the window
      And the thread beside it keeps at least 480 pixels

    @backlog @desktop
    Scenario: Each thread keeps its own right panel width
      Given the right panel is open on "Fix login" and on "Add tests"
      When the user drags the right panel's edge on "Fix login"
      And the user switches to "Add tests"
      Then the right panel on "Add tests" keeps the width it had
      When the user returns to "Fix login"
      Then the right panel is the width the user dragged it to

    @backlog @desktop @priority-low
    Scenario: Switching threads in the middle of a drag leaves both widths alone
      Given the user is dragging the right panel's edge on "Fix login"
      When the user switches to "Add tests" before letting go
      Then the right panel on "Fix login" keeps the width it had before the drag
      And the right panel on "Add tests" keeps its own width

    # The web's inline floor (apps/web/src/hooks/usePreviewPanelInlineSize.ts).
    # Proved by tst_ShellExamples.cpp (defaultShellGivesWayToTheThread).
    @desktop
    Scenario: A docked right panel leaves the thread its room
      Given the window is 1400 pixels wide
      And the right panel and the thread details are open
      Then the thread is at least 480 pixels wide
      And the right panel is narrower than the width it was given

    # The web's sheet (apps/web/src/rightPanelLayout.ts): at 980 pixels and
    # under, or wherever the panel's minimum does not fit beside the thread.
    # Proved by tst_ShellExamples.cpp (defaultShellGivesWayToTheThread).
    # Its tab can still open in the thread's centre (desktop/stage.feature).
    @desktop
    Scenario: In a narrow window the right panel opens over the thread
      Given the window is 960 pixels wide
      When the user opens the right panel
      Then it is shown as a sheet over the thread, under the header
      And the thread keeps the full width
      And the right panel cannot be resized
      When the user presses Escape
      Then the right panel is closed

    # Upstream #25389: the right panel lost its maximize control once it opened over the thread.
    @backlog @desktop @priority-low
    Scenario: The right panel over the thread can still be maximized
      Given the window is 960 pixels wide and the right panel is open over the thread
      When the user maximizes the right panel
      Then it takes the window's full width, as it does in a wide window
      When the user restores it
      Then it is shown over the thread again

    # The timeline's floor is the layout's (LayoutController's
    # contentMinimumWidth), the room the thread list leaves it too.
    # The thread details do not stay beside the sheet: under 1400 pixels only one side column is
    # open, so opening the right panel puts them away (hal-c2/hal-c2#1015, hal-c2/hal-c2#2783).
    # That leaves a 1200 pixel window room for a narrowed panel beside the thread; the sheet is
    # for a window without even that.
    @desktop
    Scenario: A right panel that would leave the thread under 480 pixels opens over it
      Given the window is 1200 pixels wide
      And the thread details are open beside the thread
      When the user opens the right panel
      Then the thread details panel is hidden
      And the thread keeps at least 480 pixels
      When the window is resized to 1000 pixels
      Then the right panel slides over the thread
      And the thread keeps at least 480 pixels
      When the user clicks the thread beside the right panel
      Then the right panel is closed

    # Proved by tst_ShellExamples.cpp (defaultShellGivesWayToTheThread).
    @desktop
    Scenario: A click beside the right panel's sheet closes it
      Given the window is 960 pixels wide
      And the right panel is open
      When the user clicks the thread beside the right panel
      Then the right panel is closed

    # Proved by tst_ShellExamples.cpp (defaultShellGivesWayToTheThread).
    @desktop
    Scenario: In a narrow window the thread details open over the thread
      Given the thread would be under 480 pixels wide beside the thread details
      When the user opens the thread details
      Then they are shown over the thread, under the header
      And the thread keeps the full width

    # The web's maximize filled the window; the desktop opens the tab in the
    # thread's centre instead and keeps the composer (desktop/stage.feature).
    @desktop
    Scenario: Opening the right panel's tab in the thread's centre
      Given the right panel is open
      When the user opens the right panel's tab in the centre
      Then the tab fills the thread's centre above the composer
      When the user opens it in the centre again
      Then the tab is back in the right panel beside the thread

    # Upstream #17327: a maximized right panel came back beside the chat after the user
    # visited Settings or another thread.
    @desktop
    Scenario: A tab opened in the centre is still there when the user comes back to the thread
      Given the right panel's tab of "t1" is open in the thread's centre
      When the user visits Settings or another thread and returns to "t1"
      Then the tab still fills "t1"'s centre
      And another thread's right panel stays where its user left it

    @desktop
    Scenario: The right panel's tabs and width survive a restart
      Given the right panel has "Diff" and "Files" tabs
      And the user switches to "Files"
      And the user drags the right panel's edge
      When the desktop quits and starts again
      And the user is looking at a thread
      Then the "Files" tab is active
      And the right panel takes the new width

    # Sources: hal-c2/hal-c2#1015, hal-c2/hal-c2#2783.
    @desktop @mobile
    Scenario: Opening the thread details puts the right panel's tab away in a window under 1400 pixels
      Given the user's shell is the built-in layout in a 1280 pixel window
      And the right panel is open
      When the user toggles the thread details panel
      Then the thread details panel is shown
      And the right panel is closed

    # Sources: hal-c2/hal-c2#1015, hal-c2/hal-c2#2783.
    @desktop @mobile
    Scenario: Opening the right panel puts the thread details away in a window under 1400 pixels
      Given the user's shell is the built-in layout in a 1280 pixel window
      And the thread details panel is shown
      When the user toggles the right panel
      Then the right panel is open
      And the thread details panel is hidden

    # Sources: hal-c2/hal-c2#1015, hal-c2/hal-c2#2783.
    @desktop @mobile
    Scenario: Shrinking the window under 1400 pixels with both side columns open keeps the thread details
      Given the user's shell is the built-in layout in a 1500 pixel window
      And the right panel is open
      And the thread details panel is shown
      When the window is resized to 1280 pixels
      Then the thread details panel is shown
      And the right panel is closed

    @desktop
    Scenario: Toggling the thread details panel
      When the user toggles the thread details panel
      Then the thread details panel is shown

    @desktop
    Scenario: Hiding the thread details panel
      Given the thread details panel is shown
      When the user toggles the thread details panel
      Then the thread details panel is hidden

    @desktop
    Scenario: The thread details panel leads to the thread it was forked from
      Given the thread was forked from "Planning"
      And the thread details panel is shown
      Then the thread details panel names "Planning" as the thread it was forked from
      When the user opens the related thread "Planning"
      Then the thread "Planning" is open
    # Upstream #26904: the user chooses which rows the thread details card shows
    @backlog @desktop @priority-low
    Scenario: The user chooses what the thread details show
      Given the thread details panel is shown
      When the user opens its context menu, or Settings > Appearance > Thread details
      And unticks "Scripts" and "Open in editor"
      Then the thread details panel no longer shows those rows, at once
      And their keyboard shortcuts still work

    # Upstream #26904: the thread details card can be chosen per row, and Reset to default brings back the standard rows.
    @backlog @desktop @priority-low
    Scenario: Reset to default brings back the standard thread details
      Given the user hid rows from the thread details
      When the user chooses "Reset to default"
      Then the thread details show the standard rows

    # Upstream #26904: with every row hidden, the thread details card offers to choose what it shows.
    @backlog @desktop @priority-low
    Scenario: Thread details with every row hidden offer to choose what to show
      Given the user hid every row that has something to show in this thread
      When the thread details panel is shown
      Then it offers "Choose what to show"

    # Upstream #26859: usage limits and context in the thread details (a Labs toggle, made a row by #26904); context moved to its own rows below (#27892)
    @backlog @desktop @priority-low
    Scenario Outline: The thread details can show how much of each limit is left
      Given the user turned on "Usage" in the thread details
      And the thread's provider reports <reading>
      When the thread details panel is shown
      Then it shows <row>

      Examples:
        | reading                                  | row                                                         |
        | its 5-hour window 60% used               | "5h" with "40% left"                                        |
        | its weekly window 85% used               | "Weekly" with "15% left", marked as running low             |
        | its weekly window 93% used               | "Weekly" with "7% left", marked as nearly out               |
        | that it cannot read its limits           | one "Limits · Unavailable" row with the provider's message  |

    @backlog @desktop @priority-low
    Scenario: Hovering a usage row in the thread details tells when it resets
      Given the thread details show the "Weekly" usage row
      When the user hovers over it
      Then it shows when the window resets and how fast it is being used
      And the time to the reset is updated once a minute

    # Upstream #38789: the pace was only in the tooltip, and choosing the row did nothing.
    @backlog @desktop @priority-low
    Scenario: A usage row in the thread details marks the even pace and leads to the usage page
      Given the thread details show the "Weekly" usage row, with half of the week left
      When the user looks at it
      Then its bar marks where even use of the window would be by now, at half
      When the user chooses the row
      Then the usage page opens

    # Upstream #27892: the Context row counted down under the Usage toggle; it now has its own
    # toggle, fills as context is used and shows tokens against the limit.
    @backlog @desktop @priority-low
    Scenario Outline: The thread details show how full the context window is
      Given the user turned on "Context window" in the thread details, and not "Usage"
      And the thread has used <used> of 200,000 context tokens
      When the thread details panel is shown
      Then it shows "Context" with "<reading>", its bar filled to <percent><mark>
      And it shows no usage limit rows

      Examples:
        | used    | reading     | percent | mark                       |
        | 144,000 | 144k / 200k | 72%     |                            |
        | 164,000 | 164k / 200k | 82%     | , marked as running low    |
        | 184,000 | 184k / 200k | 92%     | , marked as nearly full    |

    # Upstream #27892
    @backlog @desktop @priority-low
    Scenario: The context bar marks where the provider compacts on its own
      Given the user turned on "Context window" in the thread details
      And the thread's Claude compacts on its own at about 617,000 tokens of a 1,000,000 token window
      When the thread details panel is shown
      Then the context bar marks the point where Claude compacts
      And hovering it gives the exact token counts


    @backlog @desktop
    Scenario Outline: An open right panel with no tabs offers what it can show, each with a letter
      Given the right panel is open with no tabs
      And the user is not typing in a field
      When the user presses "<letter>"
      Then a <kind> tab opens in the right panel

      Examples:
        | letter | kind                  |
        | B      | browser               |
        | T      | terminal              |
        | F      | files                 |
        | D      | diff                  |
        | P      | pull request          |
        | L      | linked pull requests  |
        | M      | device                |

    # Upstream #22898: typing with nothing focused moves the keys to the composer, and that took
    # the panel's letters first when the panel opened after the window had loaded.
    @backlog @desktop @priority-low
    Scenario: An empty right panel's letters open their tab instead of going to the composer
      Given the right panel was opened with no tabs after the window had loaded
      And nothing has keyboard focus, so typing goes to the composer
      When the user presses "t"
      Then a terminal tab opens in the right panel
      And the composer is still empty
      When the user presses "x"
      Then "x" is typed into the composer

    @backlog @desktop @priority-low
    Scenario: The letters of an empty right panel are left alone while the user types
      Given the right panel is open with no tabs
      And the user is typing in the composer
      When the user types "d"
      Then "d" is typed into the composer
      And no tab opens in the right panel

    @backlog @desktop @priority-low
    Scenario: An empty right panel is worked with the arrow keys
      Given the right panel is open with no tabs
      When the user moves down the offered kinds with the arrow keys and presses Enter
      Then the highlighted kind opens as a tab

    @backlog @desktop
    Scenario Outline: An empty right panel says why a kind cannot be opened
      Given the right panel is open with no tabs
      And <situation>
      Then <kind> is listed but cannot be opened
      And it reads "<hint>"

      Examples:
        | situation                                 | kind                 | hint                                |
        | no project is open                        | terminal             | Available when a project is open.   |
        | no project is open                        | files                | Available when a project is open.   |
        | the project is not a Git repository       | diff                 | Available for Git repositories.     |
        | the thread's branch has no pull request   | pull request         | No pull request on this branch yet. |
        | the thread has no linked pull requests    | linked pull requests | No linked pull requests available.  |

    @backlog @desktop
    Scenario Outline: A right panel tab's menu closes several tabs at once
      Given the right panel has "Diff", "Files" and "Terminal" tabs in that order
      When the user chooses "<action>" from the "Files" tab's menu
      Then the right panel has <left>

      Examples:
        | action             | left                              |
        | Close              | the "Diff" and "Terminal" tabs    |
        | Close others       | only the "Files" tab              |
        | Close to the right | the "Diff" and "Files" tabs       |
        | Close all          | no tabs and is closed             |

    @backlog @desktop
    Scenario: Closing tabs is not offered where there is nothing to close
      Given the right panel has "Diff" and "Files" tabs in that order
      When the user opens the "Files" tab's menu
      Then "Close to the right" cannot be chosen
      And "Close others" can be chosen

    # Upstream #17730: tabs kept the order they were opened in.
    @backlog @desktop @priority-low
    Scenario: Right panel tabs are put in order by dragging
      Given the right panel has "Diff", "Files" and "Terminal" tabs in that order
      And the terminal is running a command
      When the user drags the "Terminal" tab before "Diff"
      Then the tabs read "Terminal", "Diff" and "Files"
      And the terminal is still running its command
      And the thread keeps that order when it is opened again

    @backlog @desktop @priority-low
    Scenario: A browser tab that opens after a reorder goes at the end
      Given the user has dragged the right panel's tabs into the order "Terminal", "Diff" and "Files"
      When the agent opens a browser tab
      Then the tabs read "Terminal", "Diff", "Files" and the browser tab

    @desktop
    Scenario: Closing the active tab moves to the tab beside it
      Given the right panel has "Diff", "Files" and "Terminal" tabs and "Files" is active
      When the user closes the "Files" tab
      Then a neighbouring tab is active
      And the right panel stays open

    @desktop
    Scenario: Closing the last tab closes the right panel
      Given the right panel has only a "Diff" tab
      When the user closes the "Diff" tab
      Then the right panel is closed

    # Upstream #26058: a last Browser tab left the panel open on its empty picker.
    @backlog @desktop
    Scenario Outline: Closing the last Browser tab closes the right panel
      Given the right panel has only a Browser tab
      When <who> closes it
      Then the right panel is closed

      Examples:
        | who                        |
        | the user                   |
        | the agent                  |
        | the user on another client |

    @desktop
    Scenario: A middle click closes a right panel tab
      Given the right panel has "Diff" and "Files" tabs
      When the user middle-clicks the "Diff" tab
      Then only the "Files" tab remains

    # Upstream #18860: middle-click closing a panel tab does not paste the primary selection.
    @backlog @desktop
    Scenario: Closing a tab with a middle click pastes nothing
      Given the user selected some text and the composer has the focus
      When the user middle-clicks a right panel tab
      Then the tab closes
      And nothing is pasted into the composer

    @backlog @desktop
    Scenario: A file tab's path can be copied from its menu
      Given the right panel has a tab for "src/cart.ts"
      When the user chooses "Copy path" from that tab's menu
      Then the file's path is on the clipboard

    @desktop
    Scenario Outline: Each right panel tab is named after what it shows
      Given the right panel has a tab showing <content>
      Then the tab is named "<name>"

      Examples:
        | content                                        | name           |
        | the thread's linked pull requests              | Pull requests  |

      @backlog
      Examples:
        | content                                        | name           |
        | the file "src/checkout/cart.ts"                | cart.ts        |
        | pull request 42                                | #42            |
        | a page titled "Shop – Cart"                    | Shop – Cart    |
        | a page without a title at "localhost:5173"     | localhost:5173 |
        | a browser tab that has not loaded a page       | Browser        |
        | the simulator "iPhone 17" that was not renamed | iPhone 17      |

    # Upstream #35255: Trackpad scrolling continues between right panel tabs.
    @desktop
    Scenario: More tabs than fit can be scrolled through
      Given the right panel has more tabs than fit across it
      When the user scrolls the tabs sideways
      Then the tabs that were out of view come into view
      And scrolling further is not offered at either end

    @desktop
    Scenario: The active tab is brought into view
      Given the right panel has more tabs than fit across it
      When a tab that is out of view becomes active
      Then that tab is scrolled into view

    @desktop
    Scenario: A narrow window shows the right panel over the thread
      Given the window is too narrow to show the thread and the right panel side by side
      When the user opens the right panel
      Then the right panel slides over the thread
      And dismissing it shows the thread again

    @desktop
    Scenario: Thread details float when there is no room beside the conversation
      Given the conversation would be too narrow with the thread details beside it
      When the user toggles the thread details panel
      Then the thread details open over the conversation instead of beside it

    @backlog @desktop
    Scenario: Thread details float while a tab fills the thread's centre
      Given a right panel tab fills the thread's centre
      When the user toggles the thread details panel
      Then the thread details open over the right panel

    @backlog @desktop @priority-low
    Scenario: Floating thread details are not reopened by a restart
      Given the thread details are open over the conversation
      When the desktop quits and starts again
      Then the thread details are not open
      And the user's choice to keep them beside the conversation is remembered

    @desktop @priority-low
    Scenario: Opening the right panel closes floating thread details
      Given the thread details are open over the conversation
      When the user opens the right panel
      Then the floating thread details close

    @desktop
    Scenario: A saved right panel whose tab kinds no longer exist opens without them
      Given the right panel was saved by an older version with a tab kind that no longer exists
      When the user opens that thread
      Then the remaining tabs are shown and the first of them is active
      And a panel left with no tabs stays closed

    @backlog @desktop
    Scenario: File tabs whose workspace is gone are dropped
      Given the right panel has a tab for a file in a worktree that was removed
      When the user opens that thread
      Then that file tab is gone
      And a tab showing an attachment of the conversation is kept

    # Legacy: apps/web/src/rightPanelStore.ts (openPullRequest, pullRequestSurfaceId)
    @desktop
    Scenario: Opening a pull request that already has a tab goes to that tab
      Given the right panel has tabs for pull requests 42 and 43 of "acme/shop"
      When the user opens pull request 42 again
      Then its tab is active
      And no tab is added

    # Legacy: apps/web/src/rightPanelStore.ts (pullRequestSurfaceId: host and environment are part of a tab's identity)
    @backlog @desktop @priority-low
    Scenario Outline: Pull requests that only look alike each get their own tab
      Given the right panel has a tab for pull request 42 of "acme/shop" on "github.com"
      When the user opens <other>
      Then the right panel has <tabs>

      Examples:
        | other                                                        | tabs                        |
        | pull request 42 of "acme/shop" on "github.example.com"       | a second tab for it         |
        | pull request 42 of "acme/shop" read from another environment | a second tab for it         |
        | pull request 42 of "acme/shop" on "GITHUB.COM"               | the one tab, now active     |

    # Upstream #30882: pressing the mouse Back or Forward buttons while the pointer was over the
    # right panel navigated the main chat instead of leaving it alone.
    @backlog @desktop @priority-low
    Scenario: Mouse Back and Forward buttons over the right panel do not navigate the main chat
      Given the user visited thread A and then thread B, and the right panel is open
      When the user presses the mouse Back button while the pointer is over the right panel
      Then the main chat stays on thread B

    # Upstream #36085: the narrow-window right panel sheet dialog had no accessible name for
    # screen readers.
    @desktop @priority-low
    Scenario: The narrow-window right panel dialog exposes the accessible name Workspace panel
      Given the desktop window is narrow so the right panel opens as a sheet dialog
      When the user opens the right panel
      Then the dialog exposes the accessible name "Workspace panel"

  Rule: Terminal drawer

    @desktop
    Scenario: Showing the terminal from the header
      Given the terminal is hidden
      When the user shows the terminal
      Then the terminal drawer opens under the thread

    @desktop
    Scenario: Hiding the terminal
      Given the terminal is shown
      When the user hides the terminal
      Then the terminal drawer closes
      And its terminals keep running

  Rule: Rearranging the shell

    @desktop
    Scenario: A user's own shell layout replaces the default
      Given the user wrote their own shell layout in the HAL-C2 home
      When the app starts
      Then the app uses the user's layout

    @desktop @backlog-desktop
    Scenario: A user's own shell layout still answers the agent
      Given the app is using the user's own shell layout
      And that layout shows the composer
      When the agent asks the user a question
      Then the question and its options show on the composer

    @desktop
    Scenario: A broken shell layout falls back to the default
      Given the user's own shell layout has an error
      When the app starts
      Then the default layout is used
      And the error is shown to the user

    @desktop
    Scenario: A shell layout change applies without restarting
      Given the app is using the user's own shell layout
      When the user saves a change to it
      Then the window reloads the layout
