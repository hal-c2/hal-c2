// Rows one under another with a line between, as shadcn's ItemGroup: a
// screen reader reads a list named by `label`, each ListRow an item in it.
//
//     ItemList {
//         label: t`Team`
//         ListRow { text: t`Ada Lovelace`; description: t`Owner` }
//         ListRow { text: t`Grace Hopper`; description: t`Member` }
//     }
//     ItemList { ground: "#fff8e6"; line: "#e0c9a6"; radius: 4; ListRow { text: t`Ada` } }
//
// What the look gives (`ground`, `line`, `radius`) a using file sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Layout

Rectangle {
    id: list

    property string label: ""
    // In a box with the look's line around it, or bare on the page.
    property bool bordered: true
    default property alias rows: box.data
    // Its ground (with `bordered`), and its border and the lines between
    // rows: the look's until set.
    property color ground: Look.base100
    property color line: Look.base300

    implicitWidth: Math.max(320, box.implicitWidth) + 2 * inset
    implicitHeight: box.implicitHeight + 2 * inset
    readonly property real inset: bordered ? 4 : 0
    radius: Look.radiusBox
    fill: bordered ? ground : rgba(0, 0, 0, 0)
    border.width: bordered ? Look.border : 0
    border.color: line

    Accessible.role: Accessible.List
    Accessible.name: label

    Box {
        id: box
        x: list.inset
        y: list.inset
        width: list.width - 2 * list.inset
        direction: Box.Column
    }

    // A line above every row but the first.
    Repeater {
        model: Math.max(0, box.children.length - 1)
        Rectangle {
            required property int index
            objectName: list.objectName.length > 0 ? `${list.objectName}-line-${index}` : ""
            x: list.inset + 12
            y: list.inset + (box.children[index + 1]?.y ?? 0)
            width: list.width - 2 * list.inset - 24
            height: Look.border
            fill: list.line
        }
    }
}
