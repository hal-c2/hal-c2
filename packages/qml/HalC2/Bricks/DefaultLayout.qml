import QtQuick
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// The built-in layout of the bricks in a ShellWindow: sidebar, header strip,
// timeline, composer, right panel, settings and terminal drawer. DefaultShell
// fills its window with it, and so does any other root that wants the
// desktop's layout beside a layout of its own (apps/mobile).
//
//   ShellWindow { id: root; DefaultLayout { anchors.fill: parent; window: root } }
Item {
    id: layout

    // The window it lays out: its route, settings section and thread list.
    required property ShellWindow window
    // Whether the layout frames the window: its tabs, sidebar band and header
    // are then the drag handle of a frameless window and carry its buttons;
    // the window's own choice (`ShellWindow.framesWindow`) unless set here.
    property bool framesWindow: window.framesWindow
    // Whether the split thread list stays visible beside Settings (true on a
    // tablet so choosing a thread in the sidebar leaves Settings directly;
    // false on desktop, where Settings takes the full window). It steps aside
    // when the page would be narrower than `settingsPageMinWidth`.
    property bool keepSidebarInSettings: false
    // The narrowest Settings page whose rows stay whole: a 220 px control, a
    // readable label beside it, and the page's margins.
    readonly property int settingsPageMinWidth: 440
    readonly property bool sidebarInSettings: keepSidebarInSettings
        && width - window.sidebarWidth - settingsNav.Layout.preferredWidth >= settingsPageMinWidth
    // A page an MC plugin added is showing: it takes the place of everything
    // right of the sidebar.
    readonly property bool pluginTab: (window.route?.tab ?? "threads") !== "threads" && !window.settingsActive
    // A frameless window's buttons (WindowControls), drawn once in the
    // window's corner so they stay there whatever is open; macOS draws its own.
    readonly property bool windowButtons: framesWindow && Theme.frameless && Qt.platform.os !== "osx"
    // What the corner lies over, which keeps `windowButtonsInset` of its
    // right end clear: the tabs, the right panel's tab strip, the thread
    // details' header, or the thread's header.
    readonly property string corner: tabsView.visible ? "tabs" : panelView.visible && panelView.open && !panelSheet ? "panel" : detailsView.visible && !detailsSheet ? "details" : "centre"
    readonly property real windowButtonsInset: windowButtons ? windowButtonsView.width + 2 * windowButtonsView.anchors.rightMargin : 0
    // macOS: the window's content reaches under its title bar (DefaultShell's
    // Qt.ExpandedClientAreaHint), which keeps AppKit's traffic lights at its
    // top left. The strips along the top are then the title band: the
    // window's drag handle, with whichever lies under the lights (`leading`)
    // starting clear of them.
    readonly property real titleBarHeight: framesWindow ? SafeArea.margins.top : 0
    readonly property bool titleBand: titleBarHeight > 0
    // TODO(hal-c2/ljos-ui#1352): SafeArea's left margin once Ljós reports
    // the lights there; until then where they end, with a margin.
    readonly property real lightsInset: !titleBand ? 0 : SafeArea.margins.left > 0 ? SafeArea.margins.left : 80
    // What lies under the lights: the tabs, the thread list, the settings
    // sections, or the centre's header.
    readonly property string leading: tabsView.visible ? "tabs" : navigation.visible ? "sidebar" : settingsNav.visible ? "settings" : "centre"

    // The window has no room for the thread list beside the thread
    // (LayoutController): shown, the list lies over the thread instead.
    readonly property bool sidebarOverlay: Shell.state.layout?.sidebarOverlay === true
    // How the columns give way as the window narrows, the thread keeping
    // `threadMinimumWidth` beside whatever is docked: first the right panel
    // goes over the thread as a sheet (at 980, or sooner when what else is
    // open leaves it no room), then the thread details do, then the thread
    // list (above).
    readonly property int threadMinimumWidth: Shell.state.layout?.contentMinimumWidth ?? 480
    readonly property real besideList: width - (navigation.visible && !sidebarOverlay ? navigation.width : 0) - (folderExplorer.visible ? folderExplorer.width : 0)
    readonly property bool detailsSheet: besideList - detailsView.implicitWidth < threadMinimumWidth
    readonly property real besidePanel: besideList - (detailsView.visible && !detailsSheet ? detailsView.implicitWidth : 0) - threadMinimumWidth
    readonly property bool panelNarrow: width <= 980 || besidePanel < panelView.minimumWidth
    readonly property bool panelSheet: panelNarrow
    // The sheet: 42% of the window up to 448, 88% up to 384 under 760.
    readonly property real panelSheetWidth: width < 760 ? Math.min(0.88 * width, 384) : Math.max(320, Math.min(0.42 * width, 448))
    // The sheet never covers the thread details: it lies over the thread,
    // left of them, unless the room beside the list is too short for both.
    readonly property real detailsShown: detailsView.visible ? detailsView.implicitWidth : 0
    readonly property real panelSheetShift: Math.max(0, Math.min(detailsShown, besideList - panelView.implicitWidth))
    // A sheet starts under the header, whose toggle puts it away again.
    readonly property real headerHeight: workspaceView.visible ? workspaceView.height : centreTitleBar ? Theme.headerHeight : chromeBand.visible ? chromeBand.height : 0
    // The route's view draws its own header line (RouteView.titleBar).
    readonly property bool centreTitleBar: threadArea.visible && threadArea.centreView.titleBar
    // Where the window is, less what changes while it stays there (the title).
    readonly property string place: [window.route?.kind, window.route?.threadKey, window.route?.draftId, window.route?.section].join("|")

    // Going somewhere from a list over the thread puts the list away, and so
    // does an Escape nothing inside wanted.
    onPlaceChanged: if (sidebarOverlay && !window.sidebarCollapsed)
        Shell.dispatch("sidebar.toggle")
    Keys.onEscapePressed: event => {
        if (sidebarOverlay && navigation.visible)
            Shell.dispatch("sidebar.toggle");
        else if (panelScrim.visible)
            Shell.dispatch("rightPanel.toggle");
        else
            event.accepted = false;
    }

    // Below this width the thread details and a right-panel tab are not both
    // open: the thread would be left under its minimum, with the composer
    // under a sheet. Opening one puts the other away, and a window that
    // shrinks under the width with both open keeps the thread details and
    // puts the right panel away.
    readonly property int oneSideColumnBelow: 1400
    readonly property bool oneSideColumn: width < oneSideColumnBelow

    onOneSideColumnChanged: {
        if (oneSideColumn && detailsView.visible && panelView.open)
            Shell.dispatch("rightPanel.toggle");
    }

    Connections {
        target: detailsView

        function onVisibleChanged() {
            if (detailsView.visible && layout.oneSideColumn && panelView.open)
                Shell.dispatch("rightPanel.toggle");
        }
    }

    Connections {
        target: panelView

        function onOpenChanged() {
            if (panelView.open && layout.oneSideColumn && detailsView.visible)
                Shell.dispatch("threadPanel.toggle");
        }
    }

    // Local QML extensions can customize one brick without copying the layout.
    property alias sidebar: sidebarView
    property alias composer: threadArea.composer
    property alias workspace: workspaceView
    property alias centreView: threadArea.centreView
    property alias rightPanel: panelView
    property alias stage: threadArea.stage
    property alias toolbar: toolbarLoader.sourceComponent
    property alias navigationPanel: sidebarExtension.sourceComponent
    // Null in a build without a terminal (Terminals.supported).
    readonly property Item terminalDrawer: terminalView.item as Item

    ColumnLayout {
        anchors.fill: parent
        spacing: 0

        ShellTabs {
            id: tabsView
            objectName: "shellTabs"
            Layout.fillWidth: true
            visible: pages.length > 0 && !layout.window.settingsActive
            window: layout.framesWindow ? layout.window : null
            windowControls: false
            trailingInset: layout.windowButtonsInset
            titleBand: layout.titleBand
            leadingInset: layout.leading === "tabs" ? layout.lightsInset : 0
        }

        Item {
            id: body

            Layout.fillWidth: true
            Layout.fillHeight: true

            RowLayout {
                id: bodyRow

                anchors.fill: parent
                spacing: 0

                // The thread list and the navigation extension, beside or under it.
                Item {
                    id: navigation
                    Layout.fillHeight: true
                    Layout.fillWidth: false
                    Layout.preferredWidth: navigationGrid.columns === 2 ? sidebarView.shownWidth + sidebarExtension.implicitWidth : sidebarExtension.active ? Math.max(300, sidebarView.shownWidth) : sidebarView.shownWidth
                    Layout.maximumWidth: Layout.preferredWidth
                    Layout.minimumWidth: 0
                    // Over the thread, it takes no room from it.
                    Layout.rightMargin: layout.sidebarOverlay ? -Layout.preferredWidth : 0
                    z: layout.sidebarOverlay ? 2 : 0
                    visible: (!layout.window.settingsActive || layout.sidebarInSettings) && !layout.window.sidebarCollapsed

                    GridLayout {
                        id: navigationGrid
                        anchors.fill: parent
                        columns: sidebarExtension.active && layout.window.width >= 1100 ? 2 : 1
                        rowSpacing: 0
                        columnSpacing: 0

                        Sidebar {
                            id: sidebarView
                            objectName: "threadSidebar"
                            // The width while its edge is dragged, else the layout's.
                            property int dragWidth: -1
                            readonly property int shownWidth: dragWidth >= 0 ? dragWidth : layout.window.sidebarWidth

                            Layout.fillHeight: true
                            Layout.fillWidth: true
                            Layout.preferredWidth: shownWidth
                            Layout.minimumWidth: 0
                            showBrand: true
                            window: layout.framesWindow ? layout.window : null
                            titleBand: layout.titleBand
                            leadingInset: layout.leading === "sidebar" ? layout.lightsInset : 0
                            topInset: layout.leading === "sidebar" ? layout.titleBarHeight : 0

                            // The right edge: drag to resize, double click for the default
                            // width. From the keyboard it is a Tab stop: the arrows move it,
                            // Enter puts the default width back.
                            MouseArea {
                                id: sidebarEdge
                                objectName: "sidebarEdge"

                                property real pressX: 0
                                property int pressWidth: 0

                                function step(by: int) {
                                    Shell.dispatch("sidebar.resize", { width: Math.max(208, sidebarView.shownWidth + by) });
                                }

                                anchors.right: parent.right
                                anchors.top: parent.top
                                anchors.bottom: parent.bottom
                                width: 6
                                // The rail keeps its width.
                                visible: !sidebarView.rail
                                cursorShape: Qt.SplitHCursor
                                preventStealing: true
                                activeFocusOnTab: true
                                Accessible.role: Accessible.Splitter
                                Accessible.name: qsTr("Resize thread list")
                                Accessible.onPressAction: Shell.dispatch("sidebar.resize", {})
                                Keys.onLeftPressed: step(-16)
                                Keys.onRightPressed: step(16)
                                Keys.onReturnPressed: Shell.dispatch("sidebar.resize", {})
                                Keys.onEnterPressed: Shell.dispatch("sidebar.resize", {})
                                onPressed: mouse => {
                                    pressX = mapToItem(navigation.parent, mouse.x, 0).x;
                                    pressWidth = sidebarView.shownWidth;
                                }
                                onPositionChanged: mouse => {
                                    if (pressed)
                                        sidebarView.dragWidth = Math.max(208, Math.round(pressWidth + mapToItem(navigation.parent, mouse.x, 0).x - pressX));
                                }
                                onReleased: {
                                    const width = sidebarView.dragWidth;
                                    sidebarView.dragWidth = -1;
                                    if (width >= 0 && width !== layout.window.sidebarWidth)
                                        Shell.dispatch("sidebar.resize", { width: width });
                                }
                                onCanceled: sidebarView.dragWidth = -1
                                onDoubleClicked: Shell.dispatch("sidebar.resize", {})

                                Rectangle {
                                    anchors.right: parent.right
                                    anchors.top: parent.top
                                    anchors.bottom: parent.bottom
                                    width: 2
                                    visible: sidebarEdge.activeFocus
                                    color: Theme.palette.color("focus", "#3b82f6")
                                }
                            }
                        }

                        Loader {
                            id: sidebarExtension
                            Layout.fillHeight: true
                            Layout.fillWidth: true
                            Layout.preferredWidth: status === Loader.Ready ? (item as Item)?.implicitWidth ?? 0 : 0
                            // Under the thread list, it starts under the title band
                            // where the list above leaves less than the band's height.
                            Layout.topMargin: layout.leading === "sidebar" && navigationGrid.columns === 1 ? Math.max(0, layout.titleBarHeight - (sidebarView.visible ? sidebarView.height : 0)) : 0
                            active: sourceComponent !== null
                            visible: active
                        }
                    }
                }

                // The folder explorer (folders.toggle), beside the thread list.
                Loader {
                    id: folderExplorer
                    objectName: "folderExplorerHost"
                    Layout.fillHeight: true
                    Layout.preferredWidth: active ? 340 : 0
                    active: (Shell.state.folders?.open ?? false) && !layout.window.settingsActive && !layout.pluginTab
                    visible: active
                    sourceComponent: FolderExplorer {}
                }

                SettingsNav {
                    id: settingsNav
                    objectName: "settingsNav"
                    Layout.fillHeight: true
                    Layout.preferredWidth: 256
                    visible: layout.window.settingsActive
                    topInset: layout.leading === "settings" ? layout.titleBarHeight : 0
                }

                // The route's column, or a plugin's page in its place.
                Item {
                    id: centre

                    Layout.fillWidth: true
                    Layout.fillHeight: true

                    ColumnLayout {
                        id: centreColumn

                        anchors.fill: parent
                        visible: !layout.pluginTab
                        spacing: 0

                        // Away from a thread (home, pull requests, usage, settings)
                        // there is no header: a band in its place, for a frameless
                        // window to be dragged by and for its buttons to lie over,
                        // unless the route's view draws its own header line (a Space).
                        Rectangle {
                            id: chromeBand
                            objectName: "chromeBand"
                            Layout.fillWidth: true
                            Layout.preferredHeight: Math.max(36, layout.titleBarHeight)
                            visible: layout.framesWindow && (Theme.frameless || layout.titleBand) && !workspaceView.visible && !tabsView.visible && !layout.centreTitleBar
                            color: Theme.palette.color("canvas", "#0f0f12")
                            Accessible.role: Accessible.TitleBar
                            Accessible.name: qsTr("Title bar")

                            DragHandler {
                                target: null
                                grabPermissions: PointerHandler.CanTakeOverFromAnything
                                onActiveChanged: if (active)
                                    layout.window.startSystemMove()
                            }

                            TapHandler {
                                // ljos-allow(focus-pointer-only): a double click on the title bar is the pointer's shortcut for the window controls' Maximize button, which the keyboard reaches
                                onDoubleTapped: layout.window.visibility === Window.Maximized ? layout.window.showNormal() : layout.window.showMaximized()
                            }

                            // The window's connection, where the header would show
                            // it: in what the band leaves beside the window's
                            // buttons and traffic lights, else at its next place.
                            ConnectionNotice {
                                rank: 1
                                anchors.right: parent.right
                                anchors.rightMargin: (layout.corner === "centre" ? layout.windowButtonsInset : 0) + Theme.space.md
                                anchors.verticalCenter: parent.verticalCenter
                                maximumWidth: chromeBand.width - anchors.rightMargin - (layout.leading === "centre" ? layout.lightsInset : 0) - Theme.space.md
                            }
                        }

                        Workspace {
                            id: workspaceView
                            objectName: "workspace"

                            Layout.fillWidth: true
                            visible: ready
                            sidebarToggle: layout.window.sidebarCollapsed
                            panelToggle: panelView.available ? panelView.open : null
                            detailsToggle: Shell.state.panel ? Shell.state.panel.detailsOpen === true : null
                            window: layout.framesWindow ? layout.window : null
                            windowControls: false
                            trailingInset: layout.corner === "centre" ? layout.windowButtonsInset : 0
                            titleBand: layout.titleBand
                            leadingInset: layout.leading === "centre" ? layout.lightsInset : 0
                        }

                        Loader {
                            id: toolbarLoader
                            objectName: "extensionToolbar"

                            Layout.fillWidth: true
                            Layout.preferredHeight: status === Loader.Ready ? (item as Item)?.implicitHeight ?? 0 : 0
                            active: sourceComponent !== null
                            visible: active
                        }

                        // The settings section showing, or the route's centre.
                        Item {
                            id: routeArea

                            Layout.fillWidth: true
                            Layout.fillHeight: true

                            SettingsHost {
                                anchors.fill: parent
                                section: layout.window.settingsSection
                                visible: layout.window.settingsActive
                            }

                            // The route's centre, with a thread's stage beside or over it.
                            ThreadArea {
                                id: threadArea

                                objectName: "threadArea"
                                anchors.fill: parent
                                visible: !layout.window.settingsActive
                                routeKind: layout.window.route?.kind ?? ""
                                bodies: layout.window.panelBodies
                                threadMinimumWidth: layout.threadMinimumWidth
                                trailingInset: layout.corner === "centre" ? layout.windowButtonsInset : 0
                            }
                        }

                        // The terminal drawer, in a build that has a terminal: the
                        // brick draws with the Ghostty module, which is then there.
                        Loader {
                            id: terminalView

                            Layout.fillWidth: true
                            // The drawer's own height, bound: Qt's layout keeps the
                            // Loader at the drawer's last height when the drawer
                            // closes, a blank band under the thread.
                            Layout.preferredHeight: (item as Item)?.implicitHeight ?? 0
                            active: Terminals.supported
                            source: active ? "TerminalDrawer.qml" : ""
                        }
                    }

                    PluginPages {
                        objectName: "pluginPages"
                        anchors.fill: parent
                        visible: layout.pluginTab
                    }
                }

                // The thread details column (threadPanel.toggle), beside the thread.
                ThreadDetailsPanel {
                    id: detailsView
                    Layout.fillHeight: true
                    trailingInset: layout.corner === "details" ? layout.windowButtonsInset : 0
                    Layout.preferredWidth: implicitWidth
                    // Over the thread, it takes no room from it.
                    Layout.leftMargin: layout.detailsSheet ? -implicitWidth : 0
                    Layout.topMargin: layout.detailsSheet ? layout.headerHeight : 0
                    z: layout.detailsSheet ? 2 : 0
                    details: Shell.state.panel?.details ?? null
                    visible: details !== null && !layout.pluginTab
                }

                RightPanel {
                    id: panelView
                    objectName: "rightPanel"

                    Layout.fillHeight: true
                    // A sheet takes no room from the thread either.
                    Layout.leftMargin: layout.panelSheet ? -implicitWidth - layout.panelSheetShift : 0
                    Layout.rightMargin: layout.panelSheet ? layout.panelSheetShift : 0
                    Layout.topMargin: layout.panelSheet ? layout.headerHeight : 0
                    z: layout.panelSheet ? 2 : 0
                    ownToggle: false
                    bodies: layout.window.panelBodies
                    resizable: !layout.panelSheet
                    trailingInset: layout.corner === "panel" ? layout.windowButtonsInset : 0
                    Layout.preferredWidth: implicitWidth
                    // The thread keeps room of its own.
                    maximumWidth: layout.panelSheet ? Math.min(layout.panelSheetWidth, layout.besideList - layout.detailsShown) : layout.besidePanel
                    visible: available && !layout.pluginTab
                }
            }
        }

        // The status bar: empty, and so absent, until a plugin fills it.
        PluginSlot {
            objectName: "statusbarSlot"
            name: "statusbar"
            visible: shown.length > 0
            Layout.fillWidth: true
            Layout.leftMargin: 12
            Layout.topMargin: 4
            Layout.bottomMargin: 4
        }
    }

    // Beside a thread list shown over the thread: a click there puts the list
    // away.
    Rectangle {
        id: sidebarScrim
        objectName: "sidebarScrim"
        visible: layout.sidebarOverlay && navigation.visible
        x: navigation.width
        y: body.y
        width: parent.width - x
        height: navigation.height
        color: Theme.palette.color("scrim", "#52000000")
        Accessible.role: Accessible.Button
        Accessible.name: qsTr("Close thread list")
        // The pointer's way out; the keyboard has the header's toggle.
        Accessible.focusable: false
        Accessible.onPressAction: Shell.dispatch("sidebar.toggle")

        MouseArea {
            anchors.fill: parent
            acceptedButtons: Qt.AllButtons
            onClicked: Shell.dispatch("sidebar.toggle")
            onWheel: wheel => wheel.accepted = true
        }
    }

    // Beside the right panel shown as a sheet: a click there puts it away.
    Rectangle {
        id: panelScrim
        objectName: "panelScrim"
        visible: layout.panelSheet && panelView.visible && panelView.open
        x: sidebarScrim.visible ? sidebarScrim.x : 0
        y: panelView.parent.y + layout.headerHeight
        width: parent.width - panelView.width - layout.panelSheetShift - x
        height: panelView.height
        color: Theme.palette.color("scrim", "#52000000")
        Accessible.role: Accessible.Button
        Accessible.name: qsTr("Close panel")
        // The pointer's way out; the keyboard has the header's toggle.
        Accessible.focusable: false
        Accessible.onPressAction: Shell.dispatch("rightPanel.toggle")

        MouseArea {
            anchors.fill: parent
            acceptedButtons: Qt.AllButtons
            onClicked: Shell.dispatch("rightPanel.toggle")
            onWheel: wheel => wheel.accepted = true
        }
    }

    // A device floated over the chat, in the window's corner.
    FloatingDevice {
        panelOpen: panelView.open
        anchors.right: parent.right
        anchors.bottom: parent.bottom
    }

    // In the window's corner, level with the buttons of the band under it.
    WindowControls {
        id: windowButtonsView
        objectName: "windowButtons"
        visible: layout.windowButtons
        window: layout.window
        buttonWidth: 32
        buttonHeight: 28
        anchors.right: parent.right
        anchors.rightMargin: 4
        y: layout.corner === "centre" && (workspaceView.visible || layout.centreTitleBar) || layout.corner === "panel" ? (Theme.headerHeight - buttonHeight) / 2 : layout.corner === "details" ? 8 : 4
    }

    ProjectFolderDrop {
        anchors.fill: parent
    }

    // Over the conversation (the route's centre and the composer under it,
    // not the terminal or the panels) files go to the draft instead: a
    // single folder there is referenced, not opened as a project (not the
    // stage beside it, nor the stage over the timeline). It is above
    // everything in `body`, so it stops short of the details shown as a
    // sheet, and is away while a list or panel over the thread has its
    // scrim: drops there are theirs (a thread row's attaches to that thread).
    ConversationDrop {
        x: body.x + centre.x + routeArea.x + threadArea.x
        y: body.y + centre.y + routeArea.y + threadArea.y + threadArea.conversationTop
        width: detailsView.visible && layout.detailsSheet ? Math.min(threadArea.conversationWidth, Math.max(0, detailsView.x - centre.x - routeArea.x - threadArea.x)) : threadArea.conversationWidth
        height: threadArea.height - threadArea.conversationTop
        visible: centreColumn.visible && threadArea.visible && threadArea.composer?.visible === true && !sidebarScrim.visible && !panelScrim.visible
        composer: threadArea.composer
    }

    // Toasts stack from the top right, under the header strip (or the band
    // a page without one has): clear of the
    // window controls, the composer and the terminal drawer's toolbar. Over
    // a right-hand panel they cover its top, which is the price of a stack
    // that never moves with the panels.
    Notifications {
        objectName: "toasts"
        anchors.top: parent.top
        anchors.right: parent.right
        anchors.topMargin: body.y + centre.y + layout.headerHeight + 16
        anchors.rightMargin: 16
        opaque: true
        maximumHeight: parent.height - anchors.topMargin - 16
    }
}
