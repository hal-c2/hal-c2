// A panel beside the control that opened it, with a title, a line about
// it and what it holds: a form to fill, a choice to make, more to read.
// shadcn's popover, daisyUI's dropdown with a card in it.
//
// Put it inside the control it belongs to. It opens below it, or on the
// `edge` it is given (Edge.Top, Edge.Left, Edge.Right), and on the other
// side where the window has no room. Built on Ljos.Controls' Popover
// (named C here, so what it holds can be this kit's own): Escape or a
// press outside closes it, a press on its control does not, and the
// keyboard moves into it and comes back.
//
//     Button {
//         id: dims
//         text: t`Dimensions`
//         onClicked: sizes.opened ? sizes.close() : sizes.open()
//         Popover {
//             id: sizes
//             title: t`Dimensions`
//             description: t`Set the size of the layer.`
//             Input { width: parent.width; label: t`Width`; text: "100%" }
//         }
//     }
//
// It grows a little as it opens; with reduced motion it only fades.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls as C
import Ljos.Layout

C.Popover {
    id: pop

    property string title: ""
    property string description: ""
    default property alias content: body.data

    // What it is drawn on, its title, its description and its edge. A
    // using file sets any of them; `surface` reads what it is drawn on.
    property color ground: Look.base100
    property color ink: Look.baseContent
    property color faint: Look.muted
    property color line: Look.base300
    readonly property color surface: ground
    property real radius: Look.radiusBox
    readonly property real enterScale: Motion.reduced ? 1 : Motion.enterScale
    readonly property bool zooming: !Motion.reduced

    width: 288
    gap: 6
    margins: 8
    padding: 16
    topPadding: padding
    bottomPadding: padding
    // The title's type; the description takes its family.
    font.pixelSize: 15
    font.weight: Font.DemiBold

    // ljos-ui does not carry a popup's Accessible properties to its node
    // yet; these are what a reader should hear once it does.
    Accessible.name: title
    Accessible.description: description

    enter: Transition {
        NumberAnimation { property: "opacity"; from: 0; to: 1; duration: Motion.enterSmall; easing.type: Easing.OutCubic }
        NumberAnimation { property: "scale"; from: pop.enterScale; to: 1; duration: Motion.enterSmall; easing.type: Easing.OutCubic }
    }

    background: Rectangle {
        id: plate
        radius: pop.radius
        fill: pop.ground
        border.width: Look.border
        border.color: pop.line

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

    contentItem: Column {
        id: column
        spacing: 6

        Text {
            visible: pop.title.length > 0
            width: column.width
            text: pop.title
            color: pop.ink
            font: pop.font
            wrap: Text.WordWrap
            Accessible.ignored: true
        }
        Text {
            visible: pop.description.length > 0
            width: column.width
            text: pop.description
            color: pop.faint
            font.family: pop.font.family
            font.pixelSize: 13
            wrap: Text.WordWrap
            Accessible.ignored: true
        }
        Column {
            id: body
            width: column.width
            spacing: 10
            topPadding: 6
            visible: children.length > 0
        }
    }
}
