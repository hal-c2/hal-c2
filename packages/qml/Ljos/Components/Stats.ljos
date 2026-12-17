// Stats side by side in one box, a line between each, as daisyUI's stats;
// `vertical` stacks them, for a narrow column. A screen reader reads a
// group named by `label` around the stats.
//
//     Stats {
//         label: t`This month`
//         Stat { title: t`Downloads`; value: "31K" }
//         Stat { title: t`New users`; value: "4,200" }
//     }
//     Stats { ground: "#fff8e6"; line: "#e0c9a6"; radius: 4; Stat { title: t`Views`; value: "9" } }
//
// What the look gives (`ground`, `line`, `radius`) a using file sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Layout

Rectangle {
    id: stats

    property string label: ""
    property bool vertical: false
    default property alias stats: grid.data
    // Its ground, and its border and the lines between: the look's until
    // set.
    property color ground: Look.base100
    property color line: Look.base300

    implicitWidth: grid.implicitWidth
    implicitHeight: grid.implicitHeight
    radius: Look.radiusBox
    fill: ground
    border.width: Look.border
    border.color: line

    Accessible.role: Accessible.Grouping
    Accessible.name: label

    // Side by side or stacked, each stat as wide as the box shares out.
    Box {
        id: grid
        width: stats.width
        direction: stats.vertical ? Box.Column : Box.Row
    }

    // The lines between: before every stat but the first, at its start
    // edge, or over it when they are stacked.
    Repeater {
        model: Math.max(0, grid.children.length - 1)
        Rectangle {
            required property int index
            objectName: stats.objectName.length > 0 ? `${stats.objectName}-line-${index}` : ""
            readonly property real afterX: grid.children[index + 1]?.x ?? 0
            readonly property real afterY: grid.children[index + 1]?.y ?? 0
            readonly property real afterWidth: grid.children[index + 1]?.width ?? 0
            x: stats.vertical ? 16 : stats.LayoutMirroring.enabled ? afterX + afterWidth : afterX
            y: stats.vertical ? afterY : 16
            width: stats.vertical ? stats.width - 32 : Look.border
            height: stats.vertical ? Look.border : stats.height - 32
            fill: stats.line
        }
    }
}
