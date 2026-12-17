// A panel that slides in from an edge of the window over a shade: a
// title, a description, what it holds, a close button in its corner and
// its actions at the foot. shadcn's sheet and drawer, daisyUI's drawer.
// With reduced motion it does not slide; it fades in and out in place.
//
// Built on Ljos.Controls' Dialog (named C here, so Button is this
// kit's own), so Escape and a press on the shade close
// it, the keyboard moves into it and comes back, and a screen reader meets
// a dialog named by its title.
//
//     Sheet {
//         id: filters
//         side: "right"
//         title: t`Filters`
//         Checkbox { text: t`Only unread` }
//         actions: [Button { text: t`Apply`; color: "primary"; onClicked: filters.accept() }]
//     }
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls as C
import Ljos.Layout
import "look.ts" as L

C.Dialog {
    id: sheet

    // The edge it comes from: "left", "right", "top" or "bottom".
    property string side: "right"
    property string description: ""
    // How far it reaches in from its edge, for a left or right sheet:
    // `sm` 320 px, `md` 384, `lg` 480, `xl` 640, never past the window
    // less 48 px of shade. A top or bottom sheet is as tall as it holds.
    property L.Size size: "md"
    default property alias content: body.data
    property alias actions: actionRow.data

    readonly property bool across: side === "left" || side === "right"
    readonly property real reach: [280, 320, 384, 480, 640][L.sizes.indexOf(size)] ?? 384
    // The window, read through what the sheet holds: a popup has no
    // window of its own to read.
    readonly property real roomWidth: column.Window.width
    readonly property real roomHeight: column.Window.height
    // Which of the two it does as it comes and goes.
    readonly property bool sliding: !Motion.reduced
    readonly property bool fading: Motion.reduced
    // What it is drawn on, its title, its description and its edge. A
    // using file sets any of them; `surface` reads what it is drawn on.
    property color ground: Look.base100
    property color ink: Look.baseContent
    property color faint: Look.muted
    property color line: Look.base300
    readonly property color surface: ground

    // How much of it is still out past its edge: 1 hidden, 0 in place.
    // Only a slide moves it; under reduced motion it stays 0.
    property real away: 0
    readonly property real distance: across ? width : height

    parent: C.Overlay.overlay
    // ljos-ui: a popup's x and y do not follow its content's Window
    // size while it is open (its width does), so a sheet open while the
    // window resizes keeps its old place until it opens again.
    width: across ? Math.min(reach, roomWidth - 48) : roomWidth
    height: across ? roomHeight : Math.min(implicitHeight, roomHeight - 48)
    x: side === "right" ? roomWidth - width + away * distance
        : side === "left" ? -away * distance
        : 0
    y: side === "bottom" ? roomHeight - height + away * distance
        : side === "top" ? -away * distance
        : 0
    modal: true
    focus: true
    padding: 24
    topPadding: padding
    bottomPadding: padding
    // The title's type; the description takes its family.
    font.pixelSize: 18
    font.weight: Font.DemiBold

    Accessible.name: title
    Accessible.description: description

    enter: Transition {
        NumberAnimation { property: "away"; from: sheet.sliding ? 1 : 0; to: 0; duration: Motion.sheetInPanel; easing.type: Easing.BezierSpline; easing.bezierCurve: [0.32, 0.72, 0, 1, 1, 1] } // Motion.drawer
        NumberAnimation { property: "opacity"; from: sheet.fading ? 0 : 1; to: 1; duration: Motion.sheetInPanel; easing.type: Easing.OutCubic }
    }
    exit: Transition {
        NumberAnimation { property: "away"; from: 0; to: sheet.sliding ? 1 : 0; duration: Motion.sheetOutPanel; easing.type: Easing.BezierSpline; easing.bezierCurve: [0.32, 0.72, 0, 1, 1, 1] } // Motion.drawer
        NumberAnimation { property: "opacity"; from: 1; to: sheet.fading ? 0 : 1; duration: Motion.sheetOutPanel; easing.type: Easing.OutCubic }
    }

    C.Overlay.modal: Rectangle { fill: Look.scrim }
    C.Overlay.modeless: Rectangle { fill: rgba(0, 0, 0, 0) }

    header: Item {}
    footer: Item {}

    background: Rectangle {
        fill: sheet.ground
        // The edge it meets the window by is square; the one inside, a
        // line on the shade.
        Rectangle {
            x: sheet.side === "right" ? 0 : sheet.side === "left" ? parent.width - Look.border : 0
            y: sheet.side === "bottom" ? 0 : sheet.side === "top" ? parent.height - Look.border : 0
            width: sheet.across ? Look.border : parent.width
            height: sheet.across ? parent.height : Look.border
            fill: sheet.line
        }
    }

    contentItem: Column {
        id: column
        spacing: 8

        Item {
            width: column.width
            height: Math.max(heading.height, close.height)

            Column {
                id: heading
                width: parent.width - close.width - 8
                spacing: 6

                Text {
                    visible: sheet.title.length > 0
                    width: heading.width
                    text: sheet.title
                    color: sheet.ink
                    font: sheet.font
                    wrap: Text.WordWrap
                    Accessible.ignored: true
                }
                Text {
                    visible: sheet.description.length > 0
                    width: heading.width
                    text: sheet.description
                    color: sheet.faint
                    font.family: sheet.font.family
                    font.pixelSize: 14
                    wrap: Text.WordWrap
                    Accessible.ignored: true
                }
            }
            Button {
                id: close
                anchors.right: parent.right
                text: t`Close`
                iconName: "x"
                square: true
                variant: "ghost"
                size: "sm"
                onClicked: sheet.reject()
            }
        }
        Column {
            id: body
            width: column.width
            spacing: 12
            topPadding: 8
            visible: children.length > 0
        }
        Item { width: 1; height: 8; visible: actionRow.children.length > 0 }
        Row {
            id: actionRow
            spacing: 8
            visible: children.length > 0
            Layout.alignment: Align.Right
        }
    }
}
