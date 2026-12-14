import QtQuick
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// The smallest complete shell, and the one to start a rice from: the
// built-in layout with a title bar of its own across the top. Copy it into
// ~/.config/hal-c2/shell/ and edit; the app reloads on save. Bricks come
// from HalC2.Bricks, data from the HalC2.Shell singletons (Shell.state,
// Shell.dispatch, Theme.*, Runtime.*). ShellWindow brings the window
// boilerplate, the error overlay and the window commands.
ShellWindow {
    id: root

    // A page an MC plugin added is showing: it takes the place of the thread.
    readonly property bool pluginTab: (root.route?.tab ?? "threads") !== "threads" && !root.settingsActive
    // macOS: the window reaches under the system's title bar, whose traffic
    // lights then sit at the left of the title bar below.
    readonly property real titleBarHeight: frame.SafeArea.margins.top
    readonly property bool underTitleBar: titleBarHeight > 0
    // A frameless window elsewhere draws its own title bar and buttons.
    readonly property bool ownTitleBar: Theme.frameless && Qt.platform.os !== "osx"

    // Its notice sits under the title bar (below), not over the title.
    connectionNotice: !ownTitleBar && !underTitleBar
    flags: Qt.platform.os === "osx" ? Qt.Window | Qt.ExpandedClientAreaHint | Qt.NoTitleBarBackgroundHint : root.ownTitleBar ? Qt.Window | Qt.FramelessWindowHint : Qt.Window

    ColumnLayout {
        id: frame

        anchors.fill: parent
        spacing: 0

        // The window's title, its drag handle and its buttons. On macOS it is
        // the system title bar's height, so the lights and the title share a
        // centre; WindowControls draws nothing there.
        TitleBar {
            id: titleBar

            objectName: "minimalTitleBar"
            Layout.fillWidth: true
            Layout.preferredHeight: root.underTitleBar ? root.titleBarHeight : implicitHeight
            visible: root.ownTitleBar || root.underTitleBar
            window: root
        }

        Rectangle {
            Layout.fillWidth: true
            Layout.preferredHeight: 1
            visible: root.ownTitleBar || root.underTitleBar
            color: Theme.palette.color("border", "#ffffff14")
        }

        // Threads, then a tab per page an MC plugin adds; hidden while there are none.
        ShellTabs {
            Layout.fillWidth: true
            visible: pages.length > 0 && !root.settingsActive
            window: root
            // The title bar above carries the window buttons.
            windowControls: false
        }

        RowLayout {
            id: columns

            Layout.fillWidth: true
            Layout.fillHeight: true
            spacing: 0

            Sidebar {
                Layout.fillHeight: true
                Layout.preferredWidth: root.sidebarCollapsed ? 0 : 256
                Layout.minimumWidth: 0
                visible: !root.settingsActive && (!root.sidebarCollapsed || width > 0)
                showBrand: true
                window: root

                // Snaps when the system or the "Reduce motion" setting asks for less motion.
                Behavior on Layout.preferredWidth {
                    enabled: !Terminals.reduceMotion

                    NumberAnimation {
                        duration: 220
                        easing.type: Easing.OutCubic
                    }
                }
            }

            SettingsNav {
                Layout.fillHeight: true
                Layout.preferredWidth: 256
                visible: root.settingsActive
            }

            ColumnLayout {
                id: thread

                Layout.fillWidth: true
                Layout.fillHeight: true
                // The thread keeps room of its own (DefaultLayout's
                // threadMinimumWidth); the right panel gives way instead.
                Layout.minimumWidth: 360
                visible: !root.pluginTab
                spacing: 0

                Workspace {
                    Layout.fillWidth: true
                    visible: ready
                    sidebarToggle: root.sidebarCollapsed
                    panelToggle: rightPanel.available ? rightPanel.open : null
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
                    visible: !root.settingsActive
                }

                Composer {
                    Layout.fillWidth: true
                    visible: ready && !root.settingsActive
                }

                TerminalDrawer {
                    Layout.fillWidth: true
                }
            }

            PluginPages {
                Layout.fillWidth: true
                Layout.fillHeight: true
                visible: root.pluginTab
            }

            RightPanel {
                id: rightPanel

                Layout.fillHeight: true
                Layout.preferredWidth: implicitWidth
                // What the thread leaves it, so a narrower window or a
                // wider drag takes no room from the thread.
                maximumWidth: Math.max(minimumWidth, columns.width - thread.x - thread.Layout.minimumWidth)
                ownToggle: false
                visible: available && !root.pluginTab
            }
        }
    }

    Notifications {
        anchors.bottom: parent.bottom
        anchors.right: parent.right
        anchors.bottomMargin: 180
        anchors.rightMargin: 16
    }

    ConnectionNotice {
        objectName: "minimalConnectionNotice"
        visible: !root.connectionNotice && shown
        y: titleBar.visible ? titleBar.height + Theme.space.sm : 12
    }
}
