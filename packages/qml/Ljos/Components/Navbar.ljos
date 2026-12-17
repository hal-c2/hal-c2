// A bar across the top of a page: a title and what goes with it at the
// start, links in the centre, actions at the end. daisyUI's navbar
// (navbar-start, navbar-center, navbar-end), and the bar shadcn builds its
// site headers from.
//
// The centre gives way first: where the three do not fit side by side,
// it is hidden and the start and end keep their places (put a Menu or a
// Sidebar's toggle at the start for a phone). On a coloured bar, give the
// buttons in it the bar's colour: `ink` is the colour read on it.
//
//     Navbar {
//         title: t`Acme`
//         center: [Button { text: t`Docs`; variant: "ghost" }]
//         end: [Button { text: t`Sign in`; color: "primary" }]
//     }
//     Navbar { title: t`Acme`; ground: "#101820"; ink: "#f2aa4c"; padding: 24; font.pixelSize: 22 }
//
// What the look gives (`ground`, `ink`, `line`, `padding`, `font`, and a
// Rectangle's own `radius`) a using file sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Layout
import "look.ts" as L

Rectangle {
    id: bar

    // The name of the site or app, drawn first at the start.
    property string title: ""
    // What a screen reader calls the bar.
    property string label: title
    // `base` is the page's own ground with a line under it; any other
    // colour fills the bar with it.
    property L.Color color: "base"
    property alias start: startRow.data
    property alias center: centerRow.data
    property alias end: endRow.data

    readonly property bool plain: color === "base"
    // Its fill, the title's colour (and the one to give what is put on
    // it), and the line under a plain bar: the look's until set.
    property color ground: plain ? Look.base100 : Look.fill(color)
    property color ink: Look.content(color)
    property color line: Look.base300
    // The space before the start and after the end; less on a phone.
    property real padding: width < 640 ? 8 : 16
    // The title's type.
    property font font
    font.pixelSize: 18
    font.weight: Font.DemiBold
    // Whether the centre has room between the start and the end.
    readonly property bool centerShown: centerRow.children.length > 0
        && (width - centerRow.implicitWidth) / 2 >= lead.x + lead.width + padding
        && (width + centerRow.implicitWidth) / 2 <= endRow.x - padding

    implicitWidth: 640
    implicitHeight: 64
    fill: ground

    Accessible.role: Accessible.ToolBar
    Accessible.name: label

    Rectangle {
        visible: bar.plain
        y: bar.height - height
        width: bar.width
        height: Math.max(Look.border, 1)
        fill: bar.line
    }

    Row {
        id: lead
        x: bar.padding
        height: bar.height
        spacing: 8

        Row {
            id: startRow
            spacing: 4
            visible: children.length > 0
            Layout.alignment: Align.VCenter
        }
        Text {
            id: titleText
            visible: bar.title.length > 0
            text: bar.title
            color: bar.ink
            font.family: bar.font.family
            font.pixelSize: bar.font.pixelSize
            font.weight: bar.font.weight
            font.italic: bar.font.italic
            elide: Text.ElideRight
            Accessible.role: Accessible.Heading
            Accessible.name: text
            Layout.alignment: Align.VCenter
        }
    }

    Row {
        id: centerRow
        visible: bar.centerShown
        x: (bar.width - width) / 2
        anchors.verticalCenter: parent.verticalCenter
        spacing: 4
    }

    Row {
        id: endRow
        x: bar.width - width - bar.padding
        anchors.verticalCenter: parent.verticalCenter
        spacing: 8
        visible: children.length > 0
    }
}
