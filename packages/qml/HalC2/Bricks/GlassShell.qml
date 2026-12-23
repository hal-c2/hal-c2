import QtQuick
import QtQuick.Controls.macOS
import QtQuick.Layouts
import Ljos.Controls.LiquidGlass
import HalC2.Shell
import HalC2.Bricks

// The Liquid Glass shell: the shape of a Mac app on macOS 26, and the
// built-in shell of the macOS build (Main.qml). It runs on any desktop.
//
// The sidebar is the window's own glass: a transparent column over the
// backdrop the theme's `window.liquidGlass` asks for (Liquid Glass on
// macOS 26, the vibrancy material before it, the compositor's blur on KDE
// and Windows), with a hairline at its trailing edge. The toolbar band has
// no fill. Its items are Ljós's macOS tool buttons in one GlassGroup, drawn
// as glass capsules while the system has Liquid Glass and as flat buttons
// otherwise. The content, composer, terminal, timeline and inspector are
// opaque, and nothing glass sits over them.
//
// Reduce Transparency turns the backdrop off (the theme store and
// platform_window), so the sidebar fills with its own colour and the
// capsules go flat. Increase Contrast draws the separators at full
// strength. Reduce Motion stops the slides.
ShellWindow {
    id: root

    readonly property color canvas: Theme.palette.color("canvas", "#fafafa")
    readonly property color hairline: LiquidGlass.highContrast || LiquidGlass.borders ? Theme.palette.color("borderStrong", "#00000066") : Theme.palette.color("sidebarBorder", "#00000014")
    // What the sidebar lays over the backdrop. macOS's materials carry their
    // own tint, so the theme's `glassTint` is light; elsewhere a compositor
    // may not blur at all, so the sidebar keeps most of its own colour.
    readonly property color glassTint: Qt.platform.os === "osx" ? Theme.palette.color("glassTint", "#f6f6f833") : Qt.alpha(Theme.palette.color("sidebar", "#f0f0f2"), 0.86)
    // The breakpoints: the sidebar goes off-canvas where the layout has no
    // room for it beside the thread (LayoutController's 208 + 480, with no
    // rail: sidebarModes below), on the rounded width reportWidth() gives
    // it, so the two never disagree. The right panel becomes a sheet under 980,
    // or sooner when the docked sidebar and folder explorer leave the thread
    // and the panel no room side by side, as in DefaultLayout. Above them
    // both sit beside the content, as in the app.
    readonly property bool compact: Math.round(width / zoom) < 688
    readonly property int threadMinimumWidth: Shell.state.layout?.contentMinimumWidth ?? 480
    // The room right of the docked columns, at their open widths, so a
    // slide never flips the panel between docked and sheet.
    readonly property real besideList: width / zoom - (root.sidebarOverlay || !root.sidebarVisible ? 0 : navigation.openWidth) - (folderExplorer.active ? folderExplorer.Layout.preferredWidth : 0)
    readonly property bool inspectorOverlay: Math.round(width / zoom) < 980 || besideList - threadMinimumWidth < rightPanel.minimumWidth
    readonly property bool sidebarVisible: !root.sidebarCollapsed || root.settingsActive
    // Settings navigation always takes the column, even in a narrow window.
    readonly property bool sidebarOverlay: root.compact && !root.settingsActive
    // A page an MC plugin added is showing: it takes the place of the thread.
    readonly property bool pluginTab: (root.route?.tab ?? "threads") !== "threads" && !root.settingsActive
    readonly property bool inspectorShown: rightPanel.available && rightPanel.open && !root.settingsActive && !root.pluginTab
    // The inspector is a sheet over the content, its toolbar included.
    readonly property bool inspectorSheet: root.inspectorOverlay && inspector.visible
    // Where the window's connection shows while it is not live: where the
    // user can press it. The toolbar, until an overlay asked for puts it
    // under the scrim; then the overlay's own band, all through its slide in
    // (the chip comes into view with it). The sheet keeps its chip, at the
    // window's edge and narrowing with what is left of the sheet, while it
    // slides out over the toolbar's place, until the toolbar's chip would
    // show whole; the chip there shrinks to its icon where a long tab leaves
    // no room for its word. The list, which never covers the toolbar's chip,
    // hands it back as it goes.
    readonly property string noticeAt: root.inspectorSheet && sheetNotice.fits && (root.inspectorShown || inspector.x < root.toolbarNoticeEnd - 0.5) ? "sheet" : root.sidebarOverlay && root.sidebarVisible ? "sidebar" : "toolbar"
    // Where the toolbar's chip ends: its gap before the trailing group.
    readonly property real toolbarNoticeEnd: content.x + trailing.x - 12
    readonly property bool overlayActive: !root.settingsActive && ((root.sidebarOverlay && root.sidebarVisible) || (root.inspectorOverlay && root.inspectorShown))
    // The sidebar slides unless the system or the "Reduce motion" setting
    // asks for less motion; the inspector moves as the app's right panel
    // does, over the "Panel animations" setting's time.
    readonly property int slideDuration: Terminals.reduceMotion || LiquidGlass.reducedMotion ? 0 : 220
    readonly property int inspectorDuration: LiquidGlass.reducedMotion ? 0 : rightPanel.model?.transitionMs ?? 0
    // Where the window is, less what changes while it stays there.
    readonly property string place: [root.route?.kind, root.route?.threadKey, root.route?.draftId, root.route?.section].join("|")
    // macOS 26's toolbar is 52 tall, 38 as View ▸ Use Small Toolbar.
    property bool smallToolbar: false
    readonly property real chromeHeight: root.smallToolbar ? 38 : Math.max(52, body.SafeArea.margins.top)
    // Where the leading group starts: past the traffic lights when they
    // share its band (their width from AppKit, or the safe area's left
    // inset), else a margin. AppKit's width is in window points and the
    // body is zoomed, so it is divided by the zoom: the group then starts
    // 10 points past the lights at every zoom.
    readonly property real leadingInset: Math.max(10, body.SafeArea.margins.left, (root.windowControlsWidth + 10) / root.zoom)
    // The thread details (threadPanel.toggle) lie over the thread rather
    // than beside it when the thread would keep less than 480 beside them.
    readonly property bool detailsSheet: content.width - (folderExplorer.visible ? folderExplorer.width : 0) - detailsView.implicitWidth < 480
    // A turn is running in the thread: the band's primary action stops it.
    readonly property bool turnRunning: !!Shell.state.composer && Shell.state.composer.isRunning === true
    property Item previousFocus: null

    // What a user's shell or a plugin fills in, as DefaultShell has them: a
    // panel beside the thread list, a toolbar under the band, and the
    // thread's stage.
    property alias navigationPanel: sidebarExtension.sourceComponent
    property alias toolbar: toolbarLoader.sourceComponent
    property alias stage: threadArea.stage

    function dismissOverlays() {
        if (root.compact && root.sidebarVisible)
            Shell.dispatch("sidebar.toggle");
        // Only a sheet that shows: an inspector hidden behind a plugin's
        // page keeps its open state for the thread.
        if (root.inspectorOverlay && root.inspectorShown)
            Shell.dispatch("rightPanel.toggle");
    }

    color: Theme.windowTransparent ? "transparent" : root.canvas
    // The list is the full one or none: a narrow window hides it until it is
    // asked for over the content, rather than drawing a rail.
    sidebarModes: false
    // AppKit keeps the traffic lights, window corners and resizing; the shell
    // draws under its transparent title bar and treats it as the top band.
    // The shell hides AppKit's title there, so the window keeps its name for
    // the Window menu and Mission Control. A theme that asks for the
    // system's frame (`window.frameless: false`) keeps the system's title
    // bar, with the band under it.
    flags: Theme.frameless ? Qt.Window | Qt.ExpandedClientAreaHint | Qt.NoTitleBarBackgroundHint : Qt.Window
    unifiedToolbar: true
    height: 860
    width: 1360

    // Going somewhere from the list over the content puts it away.
    onPlaceChanged: if (root.sidebarOverlay && root.sidebarVisible)
        Shell.dispatch("sidebar.toggle")
    onOverlayActiveChanged: {
        if (root.overlayActive) {
            root.previousFocus = root.activeFocusItem;
            body.forceActiveFocus(Qt.PopupFocusReason);
        } else if (root.previousFocus) {
            root.previousFocus.forceActiveFocus(Qt.PopupFocusReason);
            root.previousFocus = null;
        }
    }

    // A toolbar item: the macOS style's tool button, which sits on the
    // group's glass while the system has Liquid Glass and is a flat bezel
    // otherwise, around the lucide icon `glyph` names, with `text` as its
    // tooltip and accessible name, the way Mac toolbars label icon-only
    // actions. Lucide rather than SF Symbols, which only a Mac has.
    component ToolbarButton: ToolButton {
        id: toolbarButton

        property string glyph

        Accessible.name: text
        display: AbstractButton.IconOnly
        implicitWidth: 32
        implicitHeight: 28

        // The group's capsule is the glass; the button only lights under
        // the pointer, a press or while checked. The style's own bezel
        // would draw a glass per button, which the group joins into a wave
        // (hal-c2/ljos-ui#1314).
        background: Rectangle {
            color: Theme.palette.color("toolbarForeground", "#1d1d1f")
            opacity: toolbarButton.down ? 0.16 : toolbarButton.hovered || toolbarButton.checked ? 0.08 : 0
            radius: height / 2
        }

        // Below the button, as a Mac toolbar's are: Qt's default goes above,
        // which in the title band is off the top of the window.
        ToolTip {
            delay: 500
            text: toolbarButton.text
            visible: toolbarButton.hovered || toolbarButton.visualFocus
            x: Math.round((toolbarButton.width - width) / 2)
            y: toolbarButton.height + 6
        }

        contentItem: Item {
            ShellIcon {
                anchors.centerIn: parent
                color: toolbarButton.enabled ? Theme.palette.color("toolbarForeground", "#1d1d1f") : Theme.palette.color("iconMuted", "#636366")
                name: toolbarButton.glyph
                size: 17
            }
        }
    }

    // A run of toolbar buttons on one capsule of glass while the system
    // has Liquid Glass, and on nothing otherwise, as a Mac toolbar's are.
    // With none of its buttons shown it takes no room and draws no glass.
    // It never hides itself: hidden, its buttons would read as hidden too,
    // and a button shown later (the inspector's, once the thread's panel
    // arrives) would never bring it back.
    component ToolbarCapsule: Item {
        default property alias buttons: capsuleRow.data
        readonly property bool empty: capsuleRow.implicitWidth <= 0

        implicitHeight: capsuleRow.implicitHeight + 4
        implicitWidth: empty ? 0 : capsuleRow.implicitWidth + 4

        Glass {
            anchors.fill: parent
            borders: LiquidGlass.borders
            glassLook: LiquidGlass.glassLook
            highContrast: LiquidGlass.highContrast
            reducedMotion: LiquidGlass.reducedMotion
            schemeDark: Theme.appearance === "dark"
            size: LiquidGlass.small
            visible: LiquidGlass.on && !parent.empty
        }
        RowLayout {
            id: capsuleRow

            anchors.centerIn: parent
            spacing: 0
        }
    }

    component Slide: NumberAnimation {
        duration: root.slideDuration
        easing.type: Easing.OutCubic
    }

    // Drag anywhere in the title band; AppKit no longer owns that strip. A
    // double-click is the system's on a Mac (Ljós has no way to ask it yet,
    // hal-c2/ljos-ui#1288), so only elsewhere does it maximize.
    component TitleBand: Item {
        implicitHeight: root.chromeHeight

        DragHandler {
            target: null

            onActiveChanged: if (active)
                root.startSystemMove()
        }
        TapHandler {
            enabled: Qt.platform.os !== "osx"

            // ljos-allow(focus-pointer-only): a double click on the title band is the pointer's shortcut for maximizing, which the system's own window shortcuts do from the keyboard
            onDoubleTapped: root.visibility === Window.Maximized ? root.showNormal() : root.showMaximized()
        }
    }

    // A floating panel's material: Liquid Glass's `large` glass while the
    // system draws it, else the opaque `fill`.
    component Sheet: Item {
        property color fill

        anchors.fill: parent

        Rectangle {
            anchors.fill: parent
            color: parent.fill
            visible: !LiquidGlass.on
        }
        Glass {
            anchors.fill: parent
            borders: LiquidGlass.borders
            glassLook: LiquidGlass.glassLook
            highContrast: LiquidGlass.highContrast
            radius: 0
            reducedMotion: LiquidGlass.reducedMotion
            schemeDark: Theme.appearance === "dark"
            size: LiquidGlass.large
            visible: LiquidGlass.on
        }
    }

    FocusScope {
        id: body

        anchors.fill: parent

        Keys.onEscapePressed: event => {
            if (root.overlayActive)
                root.dismissOverlays();
            else
                event.accepted = false;
        }

        // Content column: one opaque canvas so text stays crisp, with the
        // header strip in the title band.
        Rectangle {
            id: content

            anchors.fill: parent
            // Bound to the animated widths, so the content follows the slide.
            anchors.leftMargin: root.sidebarOverlay ? 0 : navigation.width
            anchors.rightMargin: root.inspectorOverlay ? 0 : inspector.width
            // Clipped, the content cannot bleed under a sliding panel.
            clip: true
            color: root.canvas
            enabled: !root.overlayActive
            objectName: "glassContent"

            ColumnLayout {
                id: contentColumn

                anchors.fill: parent
                spacing: 0

                TitleBand {
                    objectName: "glassTitleBand"
                    Layout.fillWidth: true

                    Workspace {
                        anchors.fill: parent
                        // Clear of the leading group whenever it is over
                        // this column rather than the sidebar's.
                        anchors.leftMargin: Math.max(0, leading.x + leading.width + 8 - content.x)
                        anchors.rightMargin: trailing.width + 8 + (toolbarNotice.width > 0 ? toolbarNotice.width + 12 : 0) + (tally.visible ? tally.width + 12 : 0) + (statusSlot.visible ? statusSlot.width + 12 : 0)
                        color: "transparent"
                        detailsToggle: Shell.state.panel ? Shell.state.panel.detailsOpen === true : null
                        objectName: "glassWorkspace"
                        visible: ready && !root.pluginTab
                    }
                    // What the connection is up to, apart from the actions:
                    // a status, not a button of theirs. Here while no
                    // overlay's scrim lies over the toolbar (`noticeAt`).
                    Item {
                        id: toolbarNotice

                        objectName: "glassConnection"
                        anchors.right: trailing.left
                        anchors.rightMargin: 12
                        anchors.verticalCenter: parent.verticalCenter
                        height: bandNotice.implicitHeight
                        visible: root.noticeAt === "toolbar"
                        width: bandNotice.visible ? bandNotice.implicitWidth : 0

                        ConnectionNotice {
                            id: bandNotice

                            anchors.verticalCenter: parent.verticalCenter
                            // The room before the trailing group, less the
                            // agents' counts and the plugin status: the
                            // chip's word elides before either leaves the band.
                            maximumWidth: Math.max(0, trailing.x - 12 - 8 - (tally.visible ? tally.width + 12 : 0) - (statusSlot.visible ? statusSlot.width + 12 : 0))
                        }
                    }
                    // How many agents work, need you and failed: text on the
                    // band, not a capsule, since it is a status. A click on
                    // one that needs you goes to it.
                    AgentTally {
                        id: tally

                        objectName: "glassTally"
                        anchors.right: trailing.left
                        anchors.rightMargin: 12 + (toolbarNotice.width > 0 ? toolbarNotice.width + 12 : 0)
                        anchors.verticalCenter: parent.verticalCenter
                        // Its words where the band has room for them beside
                        // the title, else the icons and the numbers.
                        compact: parent.width < 72 * Theme.type.body.size
                    }
                    // The status bar's slot: what plugins show there sits in
                    // the band before the agents' counts, rather than in
                    // a strip of its own. Empty, and so absent, until a plugin
                    // fills it; it never takes more than a third of the band.
                    PluginSlot {
                        id: statusSlot

                        objectName: "statusbarSlot"
                        // Before the chip, whose popover does not move it.
                        anchors.right: trailing.left
                        anchors.rightMargin: 12 + (toolbarNotice.width > 0 ? toolbarNotice.width + 12 : 0) + (tally.visible ? tally.width + 12 : 0)
                        anchors.verticalCenter: parent.verticalCenter
                        clip: true
                        height: Math.min(implicitHeight, root.chromeHeight)
                        name: "statusbar"
                        visible: shown.length > 0
                        width: Math.min(implicitWidth, Math.floor(parent.width / 3))
                    }
                    // The trailing group: the inspector and the primary
                    // action, one glass.
                    GlassGroup {
                        id: trailing

                        objectName: "glassTrailing"
                        anchors.right: parent.right
                        anchors.rightMargin: 8
                        anchors.verticalCenter: parent.verticalCenter
                        implicitHeight: trailingRow.implicitHeight
                        implicitWidth: trailingRow.implicitWidth

                        RowLayout {
                            id: trailingRow

                            spacing: 8

                            ToolbarCapsule {
                                ToolbarButton {
                                    checked: rightPanel.open
                                    glyph: "panel-right"
                                    objectName: "glassInspectorToggle"
                                    text: rightPanel.open ? qsTr("Hide Inspector") : qsTr("Show Inspector")
                                    visible: rightPanel.available && !root.settingsActive && !root.pluginTab

                                    onClicked: Shell.dispatch("rightPanel.toggle")
                                }
                            }
                            // Stop, prominent in the accent, while a turn
                            // runs. Run stays the header's split button,
                            // which keeps its menu of the project's scripts.
                            Button {
                                Accessible.name: qsTr("Stop generation")
                                highlighted: true
                                objectName: "glassPrimaryAction"
                                text: qsTr("Stop")
                                visible: root.turnRunning && !root.settingsActive && !root.pluginTab

                                onClicked: Shell.dispatch("composer.interrupt")
                            }
                        }
                    }
                }
                // A toolbar a user's shell or a plugin adds (`toolbar`),
                // under the band as DefaultLayout has it under the header.
                Loader {
                    id: toolbarLoader

                    Layout.fillWidth: true
                    Layout.preferredHeight: status === Loader.Ready ? (item as Item)?.implicitHeight ?? 0 : 0
                    active: sourceComponent !== null
                    objectName: "extensionToolbar"
                    visible: active
                }
                // Threads, then a tab per page an MC plugin adds; hidden while
                // there are none.
                ShellTabs {
                    Layout.fillWidth: true
                    color: "transparent"
                    visible: pages.length > 0 && !root.settingsActive
                    windowControls: false
                }
                // One of the three shows; the room under the bars is always theirs.
                Item {
                    id: pageArea

                    Layout.fillHeight: true
                    Layout.fillWidth: true

                    PluginPages {
                        anchors.fill: parent
                        visible: root.pluginTab
                    }
                    SettingsHost {
                        anchors.fill: parent
                        section: root.settingsSection
                        visible: root.settingsActive
                    }

                    // The folder explorer (folders.toggle) before the
                    // conversation, and the conversation with the thread's stage
                    // beside or over it (ThreadArea), then the thread's details
                    // beside it, or over it where the thread would be left too
                    // narrow.
                    RowLayout {
                        id: conversationRow

                        anchors.fill: parent
                        spacing: 0
                        visible: !root.settingsActive && !root.pluginTab

                        Loader {
                            id: folderExplorer

                            Layout.fillHeight: true
                            Layout.preferredWidth: active ? 340 : 0
                            active: (Shell.state.folders?.open ?? false) && !root.settingsActive && !root.pluginTab
                            objectName: "folderExplorerHost"
                            visible: active

                            sourceComponent: FolderExplorer {}

                            Rectangle {
                                anchors.bottom: parent.bottom
                                anchors.right: parent.right
                                anchors.top: parent.top
                                color: root.hairline
                                width: 1
                                z: 1
                            }
                        }
                        ThreadArea {
                            id: threadArea

                            Layout.fillHeight: true
                            Layout.fillWidth: true
                            bodies: root.panelBodies
                            objectName: "threadArea"
                            routeKind: root.route?.kind ?? ""
                            threadMinimumWidth: root.threadMinimumWidth
                        }
                        ThreadDetailsPanel {
                            id: detailsView

                            Layout.fillHeight: true
                            // Over the thread, it takes no room from it.
                            Layout.leftMargin: root.detailsSheet ? -implicitWidth : 0
                            Layout.preferredWidth: implicitWidth
                            details: Shell.state.panel?.details ?? null
                            visible: details !== null
                            z: root.detailsSheet ? 2 : 0
                        }
                    }
                }
                // The drawer folds open under the composer. It keeps its open
                // height while the slot around it animates, so the document
                // never relayouts mid-slide; dragging the edge stays instant.
                Item {
                    id: terminalSlot

                    property int openHeight: 0
                    property real reveal: terminal.open ? 1 : 0

                    Layout.fillWidth: true
                    Layout.preferredHeight: Math.round(openHeight * reveal)
                    clip: true
                    objectName: "glassTerminal"
                    visible: !root.pluginTab

                    Behavior on reveal {
                        Slide {}
                    }

                    TerminalDrawer {
                        id: terminal

                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.top: parent.top
                        height: terminalSlot.openHeight
                        visible: terminalSlot.height > 0

                        onImplicitHeightChanged: if (open)
                            terminalSlot.openHeight = implicitHeight
                        onOpenChanged: if (open)
                            terminalSlot.openHeight = implicitHeight
                    }
                }
            }
            // The scroll-edge effect in place of a toolbar background: what
            // scrolls up fades out under the band. Drawn once; it does not
            // animate.
            Rectangle {
                Accessible.ignored: true
                height: 24
                objectName: "glassScrollEdge"
                width: parent.width
                y: root.chromeHeight

                gradient: Gradient {
                    GradientStop {
                        color: Qt.alpha(root.canvas, 0.8)
                        position: 0
                    }
                    GradientStop {
                        color: Qt.alpha(root.canvas, 0)
                        position: 1
                    }
                }
            }
        }
        Rectangle {
            Accessible.ignored: true
            anchors.fill: content
            color: Theme.palette.color("navigationScrim", "#33000000")
            // Fades in, and goes with the overlay: a fade out that a start-up
            // flip interrupts can leave a scrim with nothing under it.
            opacity: root.overlayActive ? 1 : 0
            visible: root.overlayActive

            Behavior on opacity {
                Slide {}
            }
            TapHandler {
                // ljos-allow(focus-pointer-only): a click outside an open overlay; Escape on the body dismisses it from the keyboard
                onTapped: root.dismissOverlays()
            }
        }

        // Sidebar column: the window's glass, the column itself transparent
        // (only tinted where the compositor may not blur), unless it floats
        // over the content in a narrow window, where it is a `large` glass
        // sheet. Beside the content it folds to zero width; over it, it
        // slides in from the edge.
        Rectangle {
            id: navigation

            // The list's width, within the Mac's 200 to 360.
            readonly property int listWidth: Math.max(200, Math.min(360, root.sidebarWidth))
            // A user's panel (`navigationPanel`) goes beside the list in a
            // wide window and under it otherwise, as in DefaultLayout.
            readonly property bool extensionShown: sidebarExtension.active && !root.settingsActive
            readonly property bool extensionBeside: extensionShown && root.width / root.zoom >= 1100
            readonly property int openWidth: extensionBeside ? listWidth + sidebarExtension.implicitWidth : extensionShown ? Math.max(300, listWidth) : listWidth

            anchors.bottom: parent.bottom
            anchors.top: parent.top
            clip: true
            color: root.sidebarOverlay ? "transparent" : !Theme.windowTransparent ? Theme.palette.color("sidebar", "#f0f0f2") : root.glassTint
            objectName: "glassNavigation"
            visible: width > 0 && x > -width
            width: root.sidebarVisible || root.sidebarOverlay ? openWidth : 0
            x: root.sidebarOverlay && !root.sidebarVisible ? -openWidth : 0

            // One eased axis per mode: the width folds beside the content, x
            // slides over it. Easing both lets one lag the other.
            Behavior on width {
                enabled: !root.sidebarOverlay

                Slide {}
            }
            Behavior on x {
                enabled: root.sidebarOverlay

                Slide {}
            }

            Sheet {
                fill: Theme.palette.color("sidebar", "#f0f0f2")
                visible: root.sidebarOverlay
            }

            // Fixed to the open width so nothing reflows while the column folds.
            ColumnLayout {
                anchors.bottom: parent.bottom
                anchors.left: parent.left
                anchors.top: parent.top
                spacing: 0
                width: navigation.openWidth

                TitleBand {
                    Layout.fillWidth: true

                    // The build's stage ("Dev", "Nightly") at the band's
                    // trailing edge, rather than a row of its own.
                    StagePill {
                        id: stagePill

                        anchors.right: parent.right
                        anchors.rightMargin: 12
                        anchors.verticalCenter: parent.verticalCenter
                        visible: !!stage && (!!stage.artwork || !!stage.pill)
                    }
                    // The connection while the list lies over the content,
                    // between the leading group and the stage.
                    Item {
                        anchors.right: stagePill.visible ? stagePill.left : parent.right
                        anchors.rightMargin: stagePill.visible ? 8 : 12
                        anchors.verticalCenter: parent.verticalCenter
                        height: sidebarNotice.implicitHeight
                        objectName: "glassSidebarNotice"
                        visible: root.noticeAt === "sidebar"
                        width: sidebarNotice.visible ? sidebarNotice.implicitWidth : 0

                        ConnectionNotice {
                            id: sidebarNotice

                            anchors.verticalCenter: parent.verticalCenter
                            // What the band leaves between the leading group,
                            // which floats over it at the list's open place,
                            // and the stage.
                            maximumWidth: navigation.openWidth - leading.x - leading.width - 8 - (stagePill.visible ? stagePill.width + 20 : 12)
                        }
                    }
                }
                Item {
                    Layout.fillHeight: true
                    Layout.fillWidth: true

                    GridLayout {
                        anchors.fill: parent
                        columnSpacing: 0
                        columns: navigation.extensionBeside ? 2 : 1
                        rowSpacing: 0

                        Sidebar {
                            Layout.fillHeight: true
                            Layout.fillWidth: true
                            Layout.preferredWidth: navigation.listWidth
                            color: "transparent"
                            objectName: "glassSidebar"
                            showStage: false
                            visible: !root.settingsActive
                        }
                        SettingsNav {
                            Layout.fillHeight: true
                            Layout.fillWidth: true
                            color: "transparent"
                            visible: root.settingsActive
                        }
                        Loader {
                            id: sidebarExtension

                            Layout.fillHeight: true
                            Layout.fillWidth: true
                            Layout.preferredWidth: status === Loader.Ready ? (item as Item)?.implicitWidth ?? 0 : 0
                            active: sourceComponent !== null
                            objectName: "glassNavigationPanel"
                            visible: navigation.extensionShown
                        }
                    }
                }
            }
            Rectangle {
                anchors.bottom: parent.bottom
                anchors.right: parent.right
                anchors.top: parent.top
                color: root.hairline
                width: 1
            }
            // Drag to resize, double-click for the default width. From the
            // keyboard it is a Tab stop: the arrows move it, Enter resets it.
            MouseArea {
                id: sidebarEdge

                property real pressX: 0
                property int pressWidth: 0

                function resize(width: int) {
                    Shell.dispatch("sidebar.resize", {
                        width: Math.max(200, Math.min(360, width))
                    });
                }

                Accessible.name: qsTr("Resize sidebar")
                Accessible.role: Accessible.Splitter
                activeFocusOnTab: true
                anchors.bottom: parent.bottom
                anchors.top: parent.top
                cursorShape: Qt.SplitHCursor
                objectName: "glassSidebarEdge"
                preventStealing: true
                visible: !root.sidebarOverlay && !root.settingsActive
                width: 6
                // At the list's edge, which a panel beside it is past.
                x: (navigation.extensionBeside ? navigation.listWidth : navigation.width) - width

                Keys.onEnterPressed: Shell.dispatch("sidebar.resize", {})
                Keys.onLeftPressed: resize(navigation.listWidth - 16)
                Keys.onReturnPressed: Shell.dispatch("sidebar.resize", {})
                Keys.onRightPressed: resize(navigation.listWidth + 16)
                onDoubleClicked: Shell.dispatch("sidebar.resize", {})
                onPressed: mouse => {
                    pressX = mapToItem(body, mouse.x, 0).x;
                    pressWidth = navigation.listWidth;
                }
                onReleased: mouse => {
                    const width = Math.round(pressWidth + mapToItem(body, mouse.x, 0).x - pressX);
                    if (width !== pressWidth)
                        resize(width);
                }
            }
        }

        // Inspector column: beside the content in a wide window, opaque
        // chrome folding to zero width; a `large` glass sheet sliding in over
        // it otherwise. Its tab row shares the title band.
        Rectangle {
            id: inspector

            // Docked, the panel's own width up to 38% of the body and the
            // room the thread leaves beside the docked columns, as
            // DefaultLayout's besidePanel: the panel is given the same cap,
            // so its resize edge moves what shows.
            readonly property real dockedMaximum: Math.floor(Math.min(body.width * 0.38, root.besideList - root.threadMinimumWidth))
            readonly property real openWidth: root.inspectorOverlay ? Math.min(360, body.width - 48) : rightPanel.openWidth

            anchors.bottom: parent.bottom
            anchors.top: parent.top
            clip: true
            color: root.inspectorOverlay ? "transparent" : Theme.palette.color("chrome", "#f0f0f2")
            objectName: "glassInspector"
            visible: width > 0 && x < body.width
            width: root.inspectorShown || root.inspectorOverlay ? openWidth : 0
            x: root.inspectorOverlay && !root.inspectorShown ? body.width : body.width - width

            Behavior on width {
                enabled: !root.inspectorOverlay

                Slide {
                    duration: root.inspectorDuration
                }
            }
            Behavior on x {
                enabled: root.inspectorOverlay

                Slide {
                    duration: root.inspectorDuration
                }
            }

            Sheet {
                fill: Theme.palette.color("chrome", "#f0f0f2")
                visible: root.inspectorOverlay
            }
            TitleBand {
                anchors.left: parent.left
                anchors.top: parent.top
                width: inspector.openWidth
            }
            // Fixed to the open width so the document keeps its size while
            // the column folds.
            RightPanel {
                id: rightPanel

                anchors.bottom: parent.bottom
                anchors.left: parent.left
                anchors.leftMargin: 1
                anchors.top: parent.top
                color: "transparent"
                // The tabs share the toolbar's line, centred in its band.
                headerHeight: root.chromeHeight
                maximumWidth: inspector.dockedMaximum
                ownToggle: false
                // As a sheet its width is the sheet's, not the panel's own.
                resizable: !root.inspectorOverlay
                // Room for the connection at the tab row's end while the
                // sheet shows its chip; none while the chip is in the
                // toolbar or the connection is live.
                trailingInset: root.noticeAt === "sheet" && sheetChip.width > 0 ? sheetChip.width + 8 : 0
                width: inspector.openWidth - 1
            }
            // The connection while the sheet covers the toolbar's, at the
            // end of the sheet's tab row; at the window's edge while the
            // sheet is sliding.
            Item {
                id: sheetChip

                anchors.right: parent.right
                anchors.rightMargin: 8 + Math.max(0, inspector.x + inspector.width - body.width)
                height: rightPanel.headerHeight
                objectName: "glassSheetNotice"
                visible: root.noticeAt === "sheet"
                width: root.inspectorSheet && sheetNotice.shown && sheetNotice.fits ? sheetNotice.implicitWidth : 0
                y: rightPanel.y

                ConnectionNotice {
                    id: sheetNotice

                    anchors.verticalCenter: parent.verticalCenter
                    // The only place in reach while the sheet's scrim lies
                    // over the toolbar: the icon alone beside a long tab.
                    compact: true
                    // What the tab row leaves: its margin, the shown tab
                    // whole, the scroll, "Open in centre" and add buttons,
                    // and the gaps either side of the chip. Never less than
                    // the icon: in a sheet too narrow for a long tab (a
                    // zoomed window) the tab gives up the icon's width, as
                    // the toolbar is out of reach under the scrim. Sliding
                    // out, no more than what is left of the sheet in the
                    // window.
                    maximumWidth: Math.min(Math.max(sheetNotice.minimumWidth, rightPanel.width - Theme.space.sm - rightPanel.activeTabWidth - 2 * Theme.control.md - 2 * rightPanel.stripHeight - 16), root.inspectorShown ? Infinity : body.width - inspector.x - 16)
                }
            }
            Rectangle {
                anchors.bottom: parent.bottom
                anchors.left: parent.left
                anchors.top: parent.top
                color: root.hairline
                width: 1
            }
        }

        // The leading group: the sidebar toggle, back and forward, one glass
        // past the traffic lights. It stays put as the sidebar comes and
        // goes, over whichever column is beneath it.
        GlassGroup {
            id: leading

            objectName: "glassLeading"
            implicitHeight: leadingRow.implicitHeight
            implicitWidth: leadingRow.implicitWidth
            x: root.leadingInset
            y: Math.round((root.chromeHeight - height) / 2)

            ToolbarCapsule {
                id: leadingRow

                anchors.fill: parent

                ToolbarButton {
                    enabled: !root.settingsActive
                    glyph: "panel-left"
                    objectName: "glassSidebarToggle"
                    text: root.sidebarVisible && !(root.sidebarOverlay && !root.sidebarVisible) ? qsTr("Hide Sidebar") : qsTr("Show Sidebar")

                    onClicked: Shell.dispatch("sidebar.toggle")
                }
                ToolbarButton {
                    enabled: root.route?.canGoBack === true
                    glyph: "chevron-left"
                    objectName: "glassBack"
                    text: qsTr("Back")

                    onClicked: Keybindings.commands.run("navigation.back")
                }
                ToolbarButton {
                    enabled: root.route?.canGoForward === true
                    glyph: "chevron-right"
                    objectName: "glassForward"
                    text: qsTr("Forward")

                    onClicked: Keybindings.commands.run("navigation.forward")
                }
            }
        }

        // Over everything but the menus: a single folder dropped on the window
        // opens as a project, as in the default layout.
        ProjectFolderDrop {
            anchors.fill: parent
            objectName: "glassFolderDrop"
        }
        // Over the conversation (the route's centre and the composer, not the
        // stage, the terminal, the details or the inspector) files go to the
        // draft, and a single folder there is referenced. Away while a panel
        // lies over the content: drops there are the panel's.
        ConversationDrop {
            composer: threadArea.composer
            height: threadArea.height - threadArea.conversationTop
            objectName: "glassConversationDrop"
            visible: conversationRow.visible && threadArea.composer?.visible === true && !root.overlayActive
            width: detailsView.visible && root.detailsSheet ? Math.min(threadArea.conversationWidth, Math.max(0, detailsView.x - threadArea.x)) : threadArea.conversationWidth
            x: content.x + contentColumn.x + pageArea.x + conversationRow.x + threadArea.x
            y: content.y + contentColumn.y + pageArea.y + conversationRow.y + threadArea.y + threadArea.conversationTop
        }
        // A device floated over the chat, in the content's corner.
        FloatingDevice {
            anchors.bottom: content.bottom
            anchors.right: content.right
            panelOpen: rightPanel.open
        }
    }
    // A stack taller than the room under the band scrolls inside the window.
    Notifications {
        objectName: "glassToasts"
        anchors.right: parent.right
        anchors.rightMargin: 20
        anchors.top: parent.top
        anchors.topMargin: root.chromeHeight + 12
        maximumHeight: parent.height - anchors.topMargin - 16
    }
}
