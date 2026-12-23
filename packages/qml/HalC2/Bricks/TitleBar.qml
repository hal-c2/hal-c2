import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// Frameless window chrome for rices that want a separate title row: drag
// anywhere, double-click to maximize, window buttons on the platform's usual
// side. DefaultShell folds these into its header strip instead. `status` is
// what the shell says at the title's end, before the connection.
Rectangle {
    id: bar

    required property Window window
    property alias status: statusRow.data

    readonly property bool controlsOnLeft: Qt.platform.os === "osx"
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")

    implicitHeight: Theme.control.lg + Theme.space.xs
    color: Theme.palette.color("chrome", "#141416")

    DragHandler {
        target: null
        grabPermissions: PointerHandler.CanTakeOverFromAnything
        onActiveChanged: if (active)
            bar.window.startSystemMove()
    }

    TapHandler {
        // ljos-allow(focus-pointer-only): a double click on the title bar is the pointer's shortcut for the window controls' Maximize button, which the keyboard reaches
        onDoubleTapped: bar.window.visibility === Window.Maximized ? bar.window.showNormal() : bar.window.showMaximized()
    }

    RowLayout {
        anchors.fill: parent
        spacing: 0

        WindowControls {
            visible: bar.controlsOnLeft
            window: bar.window
            buttonHeight: bar.implicitHeight
        }

        // In the middle of the bar, so it stays put as the status changes;
        // aside only when what is beside it reaches that far.
        Item {
            id: titleRoom

            Layout.fillWidth: true
            Layout.leftMargin: Theme.space.md
            Layout.rightMargin: Theme.space.md
            implicitWidth: titleText.implicitWidth
            implicitHeight: titleText.implicitHeight

            Label {
                id: titleText

                objectName: "titleBarTitle"
                x: Math.max(0, Math.min(titleRoom.width - width, Math.round((bar.width - width) / 2) - titleRoom.x))
                width: Math.min(implicitWidth, titleRoom.width)
                text: bar.window.title
                color: bar.foreground
                font.pixelSize: Theme.type.meta.size
                elide: Text.ElideRight
            }
        }

        RowLayout {
            id: statusRow

            Layout.alignment: Qt.AlignVCenter
            Layout.rightMargin: implicitWidth > 0 ? Theme.space.sm : 0
            spacing: Theme.space.sm
        }

        // The window's connection while no thread's header shows it.
        ConnectionNotice {
            rank: 1
            Layout.alignment: Qt.AlignVCenter
            Layout.rightMargin: Theme.space.sm
        }

        WindowControls {
            visible: !bar.controlsOnLeft
            window: bar.window
            buttonHeight: bar.implicitHeight
        }
    }
}
