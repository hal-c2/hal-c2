pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtWebEngine
import HalC2.Shell

// An MCP app a tool call returned, running under the call (Timeline loads
// it): the app's page as tall as its content says, within bounds. Full
// screen is a view of its own over the window, which the user can always
// leave; the card's own page waits while it shows, and starts again as a
// new document after it.
//
//   McpAppView { width: parent.width; app: entry.mcpApp }
Item {
    id: root

    // The timeline entry's mcpApp ({appUrl, server, tool, toolInput,
    // toolResult, itemId, threadKey}).
    property var app: null
    // The card's host and the full-screen view, for what drives the app
    // (the feature steps).
    readonly property McpAppHost host: inline
    readonly property McpAppHost fullscreenHost: whole
    readonly property Popup fullscreenView: fullscreen
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color edge: Theme.palette.color("border", "#3f3f46")

    objectName: "mcpAppView"
    implicitHeight: column.height

    Column {
        id: column
        width: parent.width
        spacing: Theme.space.xs

        Label {
            objectName: "mcpAppNotice"
            visible: inline.notice.length > 0
            width: parent.width
            text: inline.notice
            wrapMode: Text.Wrap
            color: root.muted
            font.pixelSize: Theme.type.meta.size
        }

        Row {
            visible: inline.closed
            spacing: Theme.space.sm
            Label {
                anchors.verticalCenter: parent.verticalCenter
                text: qsTr("The app was closed.")
                color: root.muted
                font.pixelSize: Theme.type.meta.size
            }
            ShellButton {
                objectName: "mcpAppReopen"
                subtle: true
                text: qsTr("Reopen")
                onClicked: inline.reopen()
            }
        }

        Rectangle {
            id: card
            visible: !inline.closed
            width: parent.width
            height: inline.contentHeight
            color: "transparent"
            border.color: root.edge
            radius: 6
            clip: true

            McpAppHost {
                id: inline
                objectName: "mcpAppHost"
                app: root.app
                theme: Theme.appearance === "dark" ? "dark" : "light"
                suspended: fullscreen.opened
                onPageChanged: inlineView.show(page)
                onPostRequested: script => inlineView.runJavaScript(script)
                onFullscreenRequested: fullscreen.open()
            }

            WebEngineView {
                id: inlineView
                objectName: "mcpAppPage"
                anchors.fill: parent
                anchors.margins: 1
                backgroundColor: "transparent"
                settings.focusOnNavigationEnabled: false
                function show(page) {
                    if (page.length > 0)
                        loadHtml(page, "");
                    else
                        url = "about:blank";
                }
                Component.onCompleted: show(inline.page)
                onJavaScriptConsoleMessage: (level, message, lineNumber, sourceID) => inline.consoleMessage(level, message, lineNumber, sourceID)
            }
        }
    }

    Popup {
        id: fullscreen
        objectName: "mcpAppFullscreen"
        parent: Overlay.overlay
        x: 0
        y: 0
        width: parent?.width ?? 0
        height: parent?.height ?? 0
        modal: true
        padding: 0
        closePolicy: Popup.CloseOnEscape
        background: Rectangle {
            color: Theme.palette.color("surface", "#18181b")
        }

        contentItem: Item {
            McpAppHost {
                id: whole
                objectName: "mcpAppFullscreenHost"
                app: fullscreen.opened ? root.app : null
                fullscreen: true
                theme: inline.theme
                onPageChanged: wholeView.show(page)
                onPostRequested: script => wholeView.runJavaScript(script)
                onExitRequested: fullscreen.close()
            }
            WebEngineView {
                id: wholeView
                objectName: "mcpAppFullscreenPage"
                anchors.fill: parent
                backgroundColor: "transparent"
                settings.focusOnNavigationEnabled: false
                function show(page) {
                    if (page.length > 0)
                        loadHtml(page, "");
                    else
                        url = "about:blank";
                }
                onJavaScriptConsoleMessage: (level, message, lineNumber, sourceID) => whole.consoleMessage(level, message, lineNumber, sourceID)
            }
            ShellButton {
                objectName: "mcpAppExitFullscreen"
                anchors.top: parent.top
                anchors.right: parent.right
                anchors.margins: Theme.space.sm
                text: qsTr("Close")
                onClicked: fullscreen.close()
            }
        }
    }
}
