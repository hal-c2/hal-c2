// A list of links, down a column or along a row, in groups under titles,
// with groups that open within it. daisyUI's menu (`menu-vertical`,
// `menu-horizontal`, `menu-title`, nested `<details>`), the list a
// Sidebar is made of.
//
// Tab goes from link to link. A group opens in place in a column, and
// below its title as a panel along a row. The menu sets each link's size
// and how it is laid out.
//
//     Menu {
//         label: t`Mail`
//         MenuTitle { text: t`Mail` }
//         MenuLink { text: t`Inbox`; iconName: "inbox"; current: true }
//         MenuLink { text: t`Sent`; iconName: "send" }
//         MenuGroup { text: t`Labels`; MenuLink { text: t`Work` } }
//     }
//     Menu { horizontal: true; MenuLink { text: t`Docs` } MenuLink { text: t`Blog` } }
//     Menu { ground: "#f3efe6"; radius: 4; padding: 12; spacing: 6; MenuLink { text: t`Home` } }
//
// Its box (`ground`, `radius`, `padding`) and the gap between its links
// (`spacing`) a using file sets; each link takes its own knobs.
import Ljos.Ui
import Ljos.Core
import Ljos.Layout
import "look.ts" as L

Rectangle {
    id: menu

    // What a screen reader calls the list.
    property string label: ""
    property bool horizontal: false
    property L.Size size: "md"
    // Drawn on a box of base-200 (daisyUI's `bg-base-200 rounded-box`), or
    // bare on what it lies on.
    property bool boxed: true
    // Only icons, as a collapsed Sidebar.
    property bool compact: false
    default property alias content: list.data

    // Its box's fill (none where not `boxed`), the space inside it, and
    // the gap between the links.
    property color ground: boxed ? Look.base200 : rgba(0, 0, 0, 0)
    property real padding: boxed ? 8 : 0
    property real spacing: 2
    readonly property real inset: padding

    implicitWidth: list.implicitWidth + 2 * inset
    // A column of links is as wide as the column it is in.
    Layout.fillWidth: !horizontal
    implicitHeight: list.implicitHeight + 2 * inset
    radius: Look.radiusBox
    fill: ground

    Accessible.role: Accessible.List
    Accessible.name: label

    Box {
        id: list
        x: menu.inset
        y: menu.inset
        width: menu.horizontal ? implicitWidth : menu.width - 2 * menu.inset
        direction: menu.horizontal ? Box.Row : Box.Column
        spacing: menu.spacing
    }

    // The menu decides how its links are drawn: a link written in it
    // takes its size, and its place in a row or a column.
    function spread(): void {
        for (const c of list.children) {
            if (typeof c === "object" && c !== null && "inMenu" in c && "size" in c && "compact" in c && "vertical" in c) {
                c.size = menu.size
                c.compact = menu.compact
                c.vertical = !menu.horizontal
            }
        }
    }
    onSizeChanged: spread()
    onCompactChanged: spread()
    onHorizontalChanged: spread()
    Component.onCompleted: spread()
}
