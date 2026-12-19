// A menu that opens from a button: rows with an icon, the keys that run
// them and a check where they toggle, in groups between separators.
// shadcn's dropdown menu, daisyUI's dropdown with a menu in it.
//
// Built on Ljos.Controls' Menu (named C here, so the rows are this kit's
// own): the arrow keys move along the rows, Return or Space runs one,
// Escape or a press outside closes it and the keyboard goes back, and a
// screen reader meets a menu of menu items, named by its `title`.
//
//     Button { id: more; text: t`Options`; onClicked: options.popup(more, 0, more.height + 4) }
//     DropdownMenu {
//         id: options
//         title: t`Options`
//         DropdownItem { text: t`New file`; iconName: "file"; shortcut: "Ctrl+N" }
//         DropdownItem { text: t`Show hidden`; checkable: true }
//         DropdownSeparator {}
//         DropdownItem { text: t`Delete`; iconName: "trash"; destructive: true }
//     }
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls as C

C.Menu {
    id: menu

    // What it is drawn on, and its edge. A using file sets either;
    // `surface` reads what it is drawn on.
    property color ground: Look.base100
    property color line: Look.base300
    readonly property color surface: ground
    property real radius: Look.radiusBox
    // What it grows from as it opens: a little smaller, or its own size
    // with reduced motion, where it only fades in.
    readonly property real enterScale: Motion.reduced ? 1 : Motion.enterScale
    readonly property bool zooming: !Motion.reduced

    padding: 4
    delegate: DropdownItem {}

    enter: Transition {
        NumberAnimation { property: "opacity"; from: 0; to: 1; duration: Motion.enterSmall; easing.type: Easing.OutCubic }
        NumberAnimation { property: "scale"; from: menu.enterScale; to: 1; duration: Motion.enterSmall; easing.type: Easing.OutCubic }
    }

    background: Rectangle {
        id: plate
        implicitWidth: 220
        implicitHeight: 40
        radius: menu.radius
        fill: menu.ground
        border.width: Look.border
        border.color: menu.line

        Rectangle {
            visible: Look.depth > 0
            z: -1
            y: 2
            width: plate.width
            height: plate.height
            radius: plate.radius
            fill: rgba(0, 0, 0, Look.dark ? 0.4 : 0.08)
        }
    }
}
