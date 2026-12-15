import QtQuick
import QtQuick.Controls.macOS
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// Glass: the shape of a Mac app on macOS 26, on any desktop. The sidebar is
// the one translucent layer, edge to edge under the title bar, with the
// sidebar toggle in it; the content column sits beside it on an opaque
// canvas behind a hairline, its header sharing the title band, so the
// window has a single row of chrome. What shows through the sidebar is the
// window system's: Liquid Glass on macOS 26, the vibrancy material before
// it, the compositor's blur on KDE and Windows. The toolbar buttons are
// Ljós's macOS controls, which it has on every platform.
ShellWindow {
    id: root

    readonly property color canvas: Theme.palette.color("canvas", "#fafafa")
    readonly property color hairline: Theme.palette.color("sidebarBorder", "#00000014")
    // What the sidebar lays over the backdrop. macOS's materials carry their
    // own tint, so the theme's `glassTint` is light; elsewhere a compositor
    // may not blur at all, so the sidebar keeps most of its own colour.
    readonly property color glassTint: Qt.platform.os === "osx" ? Theme.palette.color("glassTint", "#f6f6f833") : Qt.alpha(Theme.palette.color("sidebar", "#f0f0f2"), 0.86)
    // The breakpoints: the sidebar goes off-canvas where the layout has no
    // room for it beside the thread (LayoutController's 208 + 480, with no
    // rail: sidebarModes below), and the right panel becomes a sheet under
    // 980. Above them both sit beside the content, as in the app.
    readonly property bool compact: width / zoom < 688
    readonly property bool inspectorOverlay: width / zoom < 980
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
    readonly property string noticeAt: root.inspectorSheet && notice.fits && (root.inspectorShown || inspector.x < root.toolbarNoticeEnd - 0.5) ? "sheet" : root.sidebarOverlay && root.sidebarVisible ? "sidebar" : "toolbar"
    // Where the toolbar's chip ends: its gap before the toolbar's buttons.
    readonly property real toolbarNoticeEnd: body.width - 16 - toolbarButtons.width
    readonly property bool overlayActive: !root.settingsActive && ((root.sidebarOverlay && root.sidebarVisible) || (root.inspectorOverlay && root.inspectorShown))
    // The sidebar slides unless the system or the "Reduce motion" setting
    // asks for less motion; the inspector moves as the app's right panel
    // does, over the "Panel animations" setting's time.
    readonly property int slideDuration: Terminals.reduceMotion ? 0 : 220
    readonly property int inspectorDuration: rightPanel.model?.transitionMs ?? 0
    // Where the window is, less what changes while it stays there.
    readonly property string place: [root.route?.kind, root.route?.threadKey, root.route?.draftId, root.route?.section].join("|")
    // The window's content reaches under its title bar (macOS: AppKit's
    // compact toolbar strip, the traffic lights centred in it, reported as
    // the top safe area). Where the platform keeps its title bar above the
    // content instead, the band is the shell's own toolbar.
    readonly property bool underTitleBar: body.SafeArea.margins.top > 0
    readonly property real chromeHeight: Math.max(44, body.SafeArea.margins.top)
    // Where the first control goes: clear of the traffic lights when they
    // share its band.
    readonly property real lightsInset: root.underTitleBar ? 80 : 10
    property Item previousFocus: null

    function dismissOverlays() {
        if (root.compact && root.sidebarVisible)
            Shell.dispatch("sidebar.toggle");
        if (root.inspectorOverlay && rightPanel.open)
            Shell.dispatch("rightPanel.toggle");
    }

    function toggleMaximized() {
        root.visibility === Window.Maximized ? root.showNormal() : root.showMaximized();
    }

    color: Theme.windowTransparent ? "transparent" : root.canvas
    // The list is the full one or none: a narrow window hides it until it is
    // asked for over the content, rather than drawing a rail.
    sidebarModes: false
    // AppKit keeps the traffic lights, window corners and resizing; the shell
    // draws under its transparent title bar and treats it as the top band.
    // The shell hides AppKit's title there, so the window keeps its name for
    // the Window menu and Mission Control.
    flags: Qt.Window | Qt.ExpandedClientAreaHint | Qt.NoTitleBarBackgroundHint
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

    // A toolbar item in AppKit's clothes: the macOS style's borderless
    // button around the lucide icon `glyph` names, with `text` as its
    // tooltip and accessible name, the way Mac toolbars label icon-only
    // actions. Lucide rather than SF Symbols, which only a Mac has.
    component ToolbarButton: Button {
        id: toolbarButton

        property string glyph

        Accessible.name: text
        flat: true
        implicitWidth: 32
        implicitHeight: 28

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

    component Slide: NumberAnimation {
        duration: root.slideDuration
        easing.type: Easing.OutCubic
    }

    // Drag anywhere in the title band; AppKit no longer owns that strip.
    component TitleBand: Item {
        implicitHeight: root.chromeHeight

        DragHandler {
            target: null

            onActiveChanged: if (active)
                root.startSystemMove()
        }
        TapHandler {
            onDoubleTapped: root.toggleMaximized()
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
                anchors.fill: parent
                spacing: 0

                TitleBand {
                    objectName: "glassTitleBand"
                    Layout.fillWidth: true

                    // The traffic lights land here whenever the sidebar is away.
                    ToolbarButton {
                        id: showSidebar

                        anchors.verticalCenter: parent.verticalCenter
                        enabled: !root.settingsActive
                        glyph: "panel-left"
                        text: qsTr("Show Sidebar")
                        visible: !navigation.visible
                        x: root.lightsInset

                        onClicked: Shell.dispatch("sidebar.toggle")
                    }
                    Workspace {
                        anchors.fill: parent
                        anchors.leftMargin: navigation.visible ? 0 : showSidebar.x + showSidebar.width - 8
                        anchors.rightMargin: trailing.width + 8
                        color: "transparent"
                        visible: ready && !root.pluginTab

                        Behavior on anchors.leftMargin {
                            Slide {}
                        }
                    }
                    RowLayout {
                        id: trailing

                        anchors.right: parent.right
                        anchors.rightMargin: 8
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: 2

                        // The connection while it is not live, where a Mac
                        // toolbar shows activity; elsewhere while an overlay
                        // lies over the toolbar (`noticeAt`).
                        Item {
                            Layout.alignment: Qt.AlignVCenter
                            Layout.rightMargin: toolbarNotice.visible ? 6 : 0
                            implicitHeight: toolbarNotice.implicitHeight
                            implicitWidth: toolbarNotice.visible ? toolbarNotice.implicitWidth : 0
                            visible: root.noticeAt === "toolbar"

                            ConnectionNotice {
                                id: toolbarNotice

                                anchors.verticalCenter: parent.verticalCenter
                            }
                        }
                        RowLayout {
                            id: toolbarButtons

                            spacing: 2

                            ToolbarButton {
                                glyph: "panel-right"
                                objectName: "glassInspectorToggle"
                                text: rightPanel.open ? qsTr("Hide Inspector") : qsTr("Show Inspector")
                                visible: rightPanel.available && !root.settingsActive && !root.pluginTab

                                onClicked: Shell.dispatch("rightPanel.toggle")
                            }
                            ToolbarButton {
                                enabled: !root.settingsActive
                                glyph: "settings"
                                text: qsTr("Settings…")

                                onClicked: Shell.dispatch("settings.open")
                            }
                        }
                    }
                }
                Rectangle {
                    Layout.fillWidth: true
                    Layout.preferredHeight: 1
                    color: root.hairline
                }
                // Threads, then a tab per page an MC plugin adds; hidden while
                // there are none.
                ShellTabs {
                    Layout.fillWidth: true
                    color: "transparent"
                    visible: pages.length > 0 && !root.settingsActive
                    windowControls: false
                }
                PluginPages {
                    Layout.fillHeight: true
                    Layout.fillWidth: true
                    visible: root.pluginTab
                }
                SettingsHost {
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    section: root.settingsSection
                    visible: root.settingsActive
                }

                // The route's centre: a thread, draft, home, pull requests or usage.
                CentreHost {
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    kind: root.route?.kind ?? ""
                    visible: !root.settingsActive && !root.pluginTab
                }

                Composer {
                    Layout.fillWidth: true
                    color: root.canvas
                    visible: ready && !root.settingsActive && !root.pluginTab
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
                onTapped: root.dismissOverlays()
            }
        }

        // Sidebar column: the glass itself, only tinted, unless it floats
        // over the content in a narrow window, where it is opaque. Beside the
        // content it folds to zero width; over it, it slides in from the edge.
        Rectangle {
            id: navigation

            readonly property int openWidth: 256

            anchors.bottom: parent.bottom
            anchors.top: parent.top
            clip: true
            color: root.sidebarOverlay || !Theme.windowTransparent ? Theme.palette.color("sidebar", "#f0f0f2") : root.glassTint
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

            // Fixed to the open width so nothing reflows while the column folds.
            ColumnLayout {
                anchors.bottom: parent.bottom
                anchors.left: parent.left
                anchors.top: parent.top
                spacing: 0
                width: navigation.openWidth

                TitleBand {
                    Layout.fillWidth: true

                    ToolbarButton {
                        id: hideSidebar

                        anchors.verticalCenter: parent.verticalCenter
                        enabled: !root.settingsActive
                        glyph: "panel-left"
                        objectName: "glassSidebarToggle"
                        text: qsTr("Hide Sidebar")
                        x: root.lightsInset

                        onClicked: Shell.dispatch("sidebar.toggle")
                    }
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
                    // before the stage.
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
                            // What the band leaves between the toggle and the stage.
                            maximumWidth: navigation.openWidth - hideSidebar.x - hideSidebar.width - 8 - (stagePill.visible ? stagePill.width + 20 : 12)
                        }
                    }
                }
                Sidebar {
                    Layout.fillHeight: true
                    Layout.fillWidth: true
                    color: "transparent"
                    showStage: false
                    visible: !root.settingsActive
                }
                SettingsNav {
                    Layout.fillHeight: true
                    Layout.fillWidth: true
                    color: "transparent"
                    visible: root.settingsActive
                }
            }
            Rectangle {
                anchors.bottom: parent.bottom
                anchors.right: parent.right
                anchors.top: parent.top
                color: root.hairline
                width: 1
            }
        }

        // Inspector column: beside the content in a wide window, folding to
        // zero width; a sheet sliding in over it otherwise. Its tab row
        // shares the title band.
        Rectangle {
            id: inspector

            // Docked, the panel's own width up to 38% of the body: the panel
            // is given the same cap, so its resize edge moves what shows.
            readonly property real dockedMaximum: Math.floor(body.width * 0.38)
            readonly property real openWidth: root.inspectorOverlay ? Math.min(360, body.width - 48) : rightPanel.openWidth

            anchors.bottom: parent.bottom
            anchors.top: parent.top
            clip: true
            color: Theme.palette.color("chrome", "#f0f0f2")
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
                anchors.topMargin: root.chromeHeight - 36
                color: "transparent"
                maximumWidth: inspector.dockedMaximum
                ownToggle: false
                // As a sheet its width is the sheet's, not the panel's own.
                resizable: !root.inspectorOverlay
                // Room for the connection at the tab row's end while the
                // sheet shows its chip; none while the chip is in the
                // toolbar or the connection is live.
                trailingInset: root.noticeAt === "sheet" && sheetNotice.width > 0 ? sheetNotice.width + 8 : 0
                width: inspector.openWidth - 1
            }
            // The connection while the sheet covers the toolbar's, at the
            // end of the sheet's tab row; at the window's edge while the
            // sheet is sliding.
            Item {
                id: sheetNotice

                anchors.right: parent.right
                anchors.rightMargin: 8 + Math.max(0, inspector.x + inspector.width - body.width)
                height: rightPanel.headerHeight
                objectName: "glassSheetNotice"
                visible: root.noticeAt === "sheet"
                width: root.inspectorSheet && notice.shown && notice.fits ? notice.implicitWidth : 0
                y: rightPanel.y

                ConnectionNotice {
                    id: notice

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
                    maximumWidth: Math.min(Math.max(notice.minimumWidth, rightPanel.width - Theme.space.sm - rightPanel.activeTabWidth - 2 * Theme.control.md - 2 * rightPanel.stripHeight - 16), root.inspectorShown ? Infinity : body.width - inspector.x - 16)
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
    }
    Notifications {
        anchors.right: parent.right
        anchors.rightMargin: 20
        anchors.top: parent.top
        anchors.topMargin: root.chromeHeight + 12
    }
}
