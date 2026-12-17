// A box that scrolls what is put in it, with thin bars drawn in the
// app's theme: shadcn's scroll area. The wheel, a drag, the keys of what
// has the focus in it and a screen reader's scroll requests scroll it, as
// any ScrollView.
//
// Its bars show while the pointer is over it or it is scrolled
// (`showing: "hover"`), only while it is scrolled ("scroll"), or always,
// and fade a while after.
//
//     ScrollArea {
//         label: t`Tags`
//         width: 200; height: 280
//         bordered: true
//         Column { Repeater { model: 50; Text { text: "v1.2.0-beta." + index } } }
//     }
//
// Its fill, line and corners when bordered (`ground`, `line`, `radius`),
// what its bars' thumbs are a tint of and how thick they are (`ink`,
// `thickness`) a using file sets; the bars are `verticalBar` and
// `horizontalBar`, to set a knob of.
import Ljos.Ui
import Ljos.Core
import Ljos.Controls as C

C.ScrollView {
    id: area

    // What a screen reader calls it.
    property string label: ""
    // A line around it, on the base's ground.
    property bool bordered: false
    // When its bars show: "hover", "scroll" or "always".
    property string showing: "hover"

    // Its fill, its line and its corners: the look's while bordered, until
    // set.
    property color ground: bordered ? Look.base100 : rgba(0, 0, 0, 0)
    property color line: Look.base300
    property real radius: bordered ? Look.radiusBox : 0
    // What the bars' thumbs are a tint of, and how thick the bars are.
    property color ink: Look.baseContent
    property real thickness: 10
    // The bars, to set a knob of.
    readonly property alias verticalBar: down
    readonly property alias horizontalBar: across

    readonly property real verticalBarOpacity: down.thumbOpacity
    readonly property real horizontalBarOpacity: across.thumbOpacity

    hoverEnabled: true
    padding: bordered ? Math.max(Look.border, 1) : 0
    clip: true

    Accessible.name: label

    background: Rectangle {
        radius: area.radius
        fill: area.ground
        border.width: area.bordered ? Math.max(Look.border, 1) : 0
        border.color: area.line
    }

    C.ScrollBar.vertical: ScrollAreaBar {
        id: down
        objectName: area.objectName.length > 0 ? area.objectName + "-vertical" : ""
        parent: area
        x: area.mirrored ? area.leftPadding : area.width - width - area.rightPadding
        y: area.topPadding
        height: area.availableHeight
        ink: area.ink
        thickness: area.thickness
        showing: area.showing
        areaHovered: area.hovered
    }

    C.ScrollBar.horizontal: ScrollAreaBar {
        id: across
        objectName: area.objectName.length > 0 ? area.objectName + "-horizontal" : ""
        parent: area
        x: area.leftPadding
        y: area.height - height - area.bottomPadding
        width: area.availableWidth
        ink: area.ink
        thickness: area.thickness
        showing: area.showing
        areaHovered: area.hovered
    }
}
