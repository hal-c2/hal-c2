import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// The window's top-level tabs: Threads, then one per page a running MC plugin
// adds (Shell.state.mcPlugins.pages). Absent while no plugin adds a page. In a
// frameless window the strip is a drag handle, and carries the window buttons
// while a plugin page hides the header strip that normally has them.
Rectangle {
    id: strip

    readonly property var pages: Shell.state.mcPlugins?.pages ?? []
    readonly property string selected: Shell.state.route?.tab ?? "threads"
    readonly property var tabs: [{ key: "threads", title: qsTr("Threads"), icon: "message-square" }].concat(pages)
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#8b8b93")
    property Window window: null
    // macOS: the strip lies under the title bar (DefaultLayout.titleBand), so
    // it is the window's drag handle there too, and its tabs start
    // `leadingInset` in, clear of the traffic lights.
    property bool titleBand: false
    property real leadingInset: 0
    readonly property bool framelessChrome: window !== null && (Theme.frameless || titleBand)
    // Whether the strip carries the window buttons. A layout that draws them
    // once, in the window's corner, turns this off and says with
    // `trailingInset` how much of the strip's right end they cover.
    property bool windowControls: true
    property real trailingInset: 0
    // Tabs a finger wide and tall, for a touchscreen layout (the phone's).
    property bool touch: false

    implicitHeight: touch ? 48 : Theme.control.xl
    color: Theme.palette.color("canvas", "#0f0f12")

    DragHandler {
        enabled: strip.framelessChrome
        target: null
        grabPermissions: PointerHandler.CanTakeOverFromAnything
        onActiveChanged: if (active)
            strip.window.startSystemMove()
    }

    // The pointer's double click on the title bar. To assistive technology
    // this is the window controls' Maximize button, which the keyboard reaches.
    Item {
        anchors.fill: parent
        Accessible.ignored: true

        TapHandler {
            enabled: strip.framelessChrome
            // ljos-allow(focus-pointer-only): a double click on the title bar is the pointer's shortcut for the window controls' Maximize button, which the keyboard reaches
            onDoubleTapped: strip.window.visibility === Window.Maximized ? strip.window.showNormal() : strip.window.showMaximized()
        }
    }

    RowLayout {
        anchors.fill: parent
        anchors.leftMargin: Math.max(Theme.space.sm, strip.leadingInset)
        anchors.rightMargin: strip.trailingInset
        spacing: Theme.space.xxs

        // The tabs, scrolled sideways when there are more than fit: a
        // phone's width holds two or three.
        Flickable {
            id: scroller

            Layout.fillWidth: true
            Layout.fillHeight: true
            contentWidth: tabsRow.implicitWidth
            contentHeight: height
            flickableDirection: Flickable.HorizontalFlick
            interactive: contentWidth > width
            boundsBehavior: Flickable.StopAtBounds
            clip: interactive
            // The chosen tab, revealed again when the strip narrows: a
            // narrower strip keeps its scroll, which can leave the tab cut off.
            property Item activeTab: null
            onWidthChanged: if (activeTab)
                Qt.callLater(edges.reveal, activeTab)

            ShellTabEdges {
                id: edges

                target: scroller
                surface: strip.color
            }

            RowLayout {
                id: tabsRow

                height: scroller.height
                spacing: Theme.space.xxs

                Repeater {
                    model: strip.tabs

                    delegate: AbstractButton {
                        id: tab

                        required property var modelData
                        readonly property bool active: strip.selected === modelData.key

                        objectName: "tab:" + modelData.key
                        implicitWidth: row.implicitWidth + 2 * (strip.touch ? Theme.space.md : Theme.space.sm)
                        implicitHeight: strip.touch ? Math.max(44, Theme.control.md) : Theme.control.md
                        Layout.alignment: Qt.AlignVCenter
                        hoverEnabled: true
                        Accessible.role: Accessible.PageTab
                        Accessible.name: modelData.title
                        Keys.onReturnPressed: clicked()
                        Keys.onEnterPressed: clicked()
                        onClicked: Shell.dispatch("tabs.select", { key: tab.modelData.key })
                        // The chosen tab comes into view when the strip scrolls.
                        onActiveChanged: if (active) {
                            scroller.activeTab = tab;
                            edges.reveal(tab);
                        }
                        // So does one the keyboard reaches.
                        onVisualFocusChanged: if (visualFocus)
                            edges.reveal(tab)
                        background: Rectangle {
                            color: tab.active ? Theme.palette.color("surfaceRaised", "#1f1f24") : tab.hovered || tab.visualFocus ? Theme.palette.color("surface", "#141416") : "transparent"
                            radius: Theme.radiusSm
                            // Keyboard focus draws a ring: the fill alone does not
                            // change on the active tab, whose fill already shows.
                            border.width: tab.visualFocus ? 1 : 0
                            border.color: Theme.palette.color("focus", "#3b82f6")
                        }

                        RowLayout {
                            id: row

                            anchors.centerIn: parent
                            spacing: Theme.space.xs

                            ShellIcon {
                                visible: (tab.modelData.icon ?? "").length > 0
                                name: tab.modelData.icon ?? ""
                                size: Theme.icon.sm
                                color: tab.active ? strip.foreground : strip.muted
                                Layout.alignment: Qt.AlignVCenter
                            }

                            Text {
                                text: tab.modelData.title
                                color: tab.active ? strip.foreground : strip.muted
                                font.pixelSize: strip.touch ? Theme.type.body.size : Theme.type.meta.size
                                Layout.alignment: Qt.AlignVCenter
                            }
                        }
                    }
                }
            }
        }

        // The window's connection while no thread's header shows it.
        ConnectionNotice {
            rank: 1
            Layout.alignment: Qt.AlignVCenter
            Layout.rightMargin: Theme.space.sm
        }

        WindowControls {
            window: strip.window
            buttonWidth: Theme.control.lg
            buttonHeight: Theme.control.md
            visible: strip.framelessChrome && strip.windowControls && strip.selected !== "threads" && Qt.platform.os !== "osx"
            Layout.alignment: Qt.AlignVCenter
        }
    }
}
