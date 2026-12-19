import QtQuick
import HalC2.Bricks
import HalC2.Shell

// A drag grip the keyboard can reach: set `activeFocusOnTab: true` (the lint reads
// it on the instance), then Tab focuses it and the arrows along its
// axes ask for a step (`moved`), Shift for five steps, Home and End for the
// limits (`jumped`). The pointer side stays with the MouseArea inside it; the
// owner decides what a step is worth. Focus draws a ring around it.
//
//   KeyGrip { name: qsTr("Resize"); activeFocusOnTab: true; alongX: true; onMoved: dx => size += dx * 16 }
Rectangle {
    id: grip

    property string name
    property bool alongX: true
    property bool alongY: false
    // Pixels the focus ring reaches past (or, when positive, inside) the grip.
    property int ringInset: -2

    // dx and dy are -1, 0 or 1 steps, times five with Shift: right and down are positive.
    signal moved(int dx, int dy)
    // Home asks for the start (`toEnd` false), End for the end.
    signal jumped(bool toEnd)

    Accessible.role: Accessible.Grip
    Accessible.name: grip.name
    Accessible.focusable: true

    Keys.onPressed: event => {
        const times = event.modifiers & Qt.ShiftModifier ? 5 : 1;
        const dx = grip.alongX ? (event.key === Qt.Key_Right ? times : event.key === Qt.Key_Left ? -times : 0) : 0;
        const dy = grip.alongY ? (event.key === Qt.Key_Down ? times : event.key === Qt.Key_Up ? -times : 0) : 0;
        if (dx !== 0 || dy !== 0) {
            event.accepted = true;
            grip.moved(dx, dy);
        } else if (event.key === Qt.Key_Home || event.key === Qt.Key_End) {
            event.accepted = true;
            grip.jumped(event.key === Qt.Key_End);
        }
    }

    Rectangle {
        objectName: "keyGripRing"
        anchors.fill: parent
        anchors.margins: grip.ringInset
        visible: grip.activeFocus
        color: "transparent"
        border.width: 2
        border.color: Theme.palette.color("focus", "#3b82f6")
        radius: 2
    }
}
