import QtQuick
import HalC2.Shell

// A ShellIcon that moves while something is under way: "spin" turns it (a
// reconnect), "pulse" breathes it (waiting, slow). The motion is stepped at
// ten frames a second, not tied to the display's refresh, and stops while the
// icon is hidden or the app is in the background, so a long outage never
// keeps the GPU busy. "none" holds it still.
Item {
    id: status

    property string name: ""
    property real size: Theme.icon.md
    property color color: Theme.palette.color("text", "#e4e4e7")
    property string motion: "none"

    // The step the motion is at; ten a second.
    property int phase: 0
    readonly property bool moving: motion !== "none" && visible && Qt.application.state === Qt.ApplicationActive

    implicitWidth: size
    implicitHeight: size
    Accessible.ignored: true
    onMovingChanged: if (!moving)
        phase = 0

    ShellIcon {
        anchors.centerIn: parent
        name: status.name
        size: status.size
        color: status.color
        // A twelfth of a turn a step: a full turn every 1.2 s.
        rotation: status.motion === "spin" ? status.phase % 12 * 30 : 0
        // One breath every 1.6 s, never fainter than a third.
        opacity: status.motion === "pulse" ? 0.66 + 0.34 * Math.cos(status.phase % 16 * Math.PI / 8) : 1
    }

    Timer {
        interval: 100
        repeat: true
        running: status.moving
        onTriggered: status.phase = (status.phase + 1) % 48
    }
}
