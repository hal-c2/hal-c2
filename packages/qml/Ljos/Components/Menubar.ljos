// A row of menus across the top of an app or a window: File, Edit,
// View… each opens a DropdownMenu below it. shadcn's menubar.
//
// A click, Space or the down arrow opens a menu and the keyboard goes into
// it (Escape gives it back to the title); the left and right arrows go
// from title to title, round at the ends; pointing at another title while
// a menu is open opens that one instead. A screen reader meets a menu bar
// of menu items that open menus.
//
//     Menubar {
//         label: t`Editor`
//         MenubarMenu {
//             title: t`File`
//             DropdownItem { text: t`New`; shortcut: "Ctrl+N" }
//         }
//         MenubarMenu { title: t`Edit`; DropdownItem { text: t`Undo` } }
//     }
//
// Its fill, edge, corners, the space inside and the gap between its
// titles (`ground`, `line`, `radius`, `padding`, `spacing`) a using file
// sets; each title takes its own.
import Ljos.Ui
import Ljos.Core
import Ljos.Layout
import "look.ts" as L

Rectangle {
    id: bar

    // What a screen reader calls the bar.
    property string label: ""
    property L.Size size: "md"
    default property alias content: row.data

    // The menu that is open, or -1; the menus watch it.
    property int openIndex: -1
    // The title the arrow keys took the keyboard to, or -1.
    property int focusIndex: -1
    readonly property bool inMenubar: true
    // Its fill and edge: the look's until set.
    property color ground: Look.base100
    property color line: Look.base300
    // The space before the first title and after the last, and between them.
    property real padding: 4
    property real spacing: 2

    implicitWidth: row.implicitWidth + 2 * padding
    implicitHeight: L.fieldHeight(size)
    radius: Look.radiusField + 2
    fill: ground
    border.width: Look.border
    border.color: line

    Accessible.role: Accessible.MenuBar
    Accessible.name: label

    Row {
        id: row
        x: bar.padding
        anchors.verticalCenter: parent.verticalCenter
        spacing: bar.spacing
    }

    // Tells each menu its place, how many there are, and which is open or
    // has the keyboard: a menu cannot hold the bar, so it is told.
    function spread(): void {
        const menus = row.children.filter(c => typeof c === "object" && c !== null && "inMenubarMenu" in c)
        for (let i = 0; i < menus.length; i++) {
            const c = menus[i]
            if (typeof c !== "object" || c === null || !("inMenubarMenu" in c))
                continue
            c.index = i
            c.count = menus.length
            c.size = bar.size
            c.openIndex = bar.openIndex
            c.focusIndex = bar.focusIndex
        }
    }
    onOpenIndexChanged: spread()
    onFocusIndexChanged: spread()
    onSizeChanged: spread()
    Component.onCompleted: spread()
}
