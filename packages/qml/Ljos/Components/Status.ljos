// A small dot that says how something is, as daisyUI's status: online,
// away, failing. `pulse` sends a ring out from it, as daisyUI's ping; with
// reduced motion the ring does not grow, the dot breathes in place. A
// screen reader reads a picture named by `label`; without one it reads
// nothing (the text beside the dot says it).
//
//     Status { color: "success"; label: t`Online` }
//     Status { color: "error"; pulse: true; label: t`Server down` }
//     Status { ground: "#0e7c66"; radius: 2; width: 12; height: 12 }
//
// What the look gives (`ground`, `radius`) a using file sets; its size is
// `size`, or a width and a height.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import "look.ts" as L

Item {
    id: status

    property L.Color color: "base"
    property L.Size size: "md"
    property string label: ""
    // A ring goes out from the dot, over and over, to draw the eye.
    property bool pulse: false

    // The dot's colour and the ring's: a mark on the base, 3:1 against it
    // in every theme, until set.
    property color ground: color === "base" ? Look.muted : Look.ink(color, 3)
    // The dot's corners: round until set.
    property real radius: width / 2
    readonly property color mark: ground
    readonly property real side: [6, 8, 10, 12, 16][L.sizes.indexOf(size)] ?? 10
    // How it draws the eye: the ring grows out, or with reduced motion the
    // dot breathes where it is.
    readonly property bool pinging: pulse && visible && !Motion.reduced
    readonly property bool breathing: pulse && visible && Motion.reduced
    readonly property real ringScale: ring.scale
    readonly property real dotOpacity: dot.opacity

    implicitWidth: side
    implicitHeight: side

    Accessible.role: Accessible.Graphic
    Accessible.name: label
    Accessible.ignored: label.length === 0

    Rectangle {
        id: ring
        anchors.fill: parent
        radius: status.radius
        fill: status.mark
        visible: status.pinging
        opacity: 0
        ParallelAnimation {
            running: status.pinging
            loops: Animation.Infinite
            onRunningChanged: if (!running) { ring.scale = 1; ring.opacity = 0 }
            NumberAnimation { target: ring; property: "scale"; from: 1; to: 2.4; duration: Motion.loopSmall; easing.type: Easing.OutCubic }
            NumberAnimation { target: ring; property: "opacity"; from: 0.7; to: 0; duration: Motion.loopSmall; easing.type: Easing.OutCubic }
        }
    }
    Rectangle {
        id: dot
        objectName: status.objectName.length > 0 ? `${status.objectName}-dot` : ""
        anchors.fill: parent
        radius: status.radius
        fill: status.mark
        SequentialAnimation on opacity {
            running: status.breathing
            loops: Animation.Infinite
            onRunningChanged: if (!running) dot.opacity = 1
            NumberAnimation { to: 0.35; duration: 800; easing.type: Easing.InOutSine }
            NumberAnimation { to: 1; duration: 800; easing.type: Easing.InOutSine }
        }
    }
}
