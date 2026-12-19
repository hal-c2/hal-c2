// Something is under way: a ring that turns. With reduced motion it does
// not turn; it breathes (its opacity rises and falls), so it still says
// "busy" without moving.
//
//     Spinner { size: "sm"; tone: "primary" }
//     Spinner { ink: "#0e7c66"; iconName: "loader" }
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls
import "look.ts" as L

Item {
    id: spinner

    property L.Size size: "md"
    // A colour of the look by name; `ink` sets it outright.
    property L.Color tone: "base"
    property color ink: Look.ink(tone, 3)
    property bool running: visible
    // The mark that turns: a Lucide name.
    property string iconName: "loader-circle"
    // Which of the two it is doing: turning, or breathing under reduced
    // motion.
    readonly property bool turning: running && !Motion.reduced
    readonly property bool breathing: running && Motion.reduced

    implicitWidth: L.iconSize(size)
    implicitHeight: implicitWidth

    Accessible.role: Accessible.ProgressBar
    Accessible.name: t`Loading`

    Glyph {
        id: ring
        anchors.fill: parent
        name: spinner.iconName
        size: spinner.width
        color: spinner.ink

        RotationAnimation on rotation {
            running: spinner.turning
            from: 0
            to: 360
            duration: 900
            loops: Animation.Infinite
        }
        SequentialAnimation on opacity {
            running: spinner.breathing
            loops: Animation.Infinite
            NumberAnimation { from: 1; to: 0.35; duration: 700 }
            NumberAnimation { from: 0.35; to: 1; duration: 700 }
        }
    }
}
