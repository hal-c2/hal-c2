// A modal box over a shade, centred in the window: a title, a
// description, what it is about, and its actions at the end of its foot.
// Built on Ljos.Controls' Dialog, so Escape closes it, the keyboard moves
// into it as it opens, and a screen reader meets a dialog named by its
// title and described by its description. As it closes the keyboard goes
// back to the item that had it (the popup does that).
//
// `alert: true` makes shadcn's alert dialog: a press outside does not
// close it, and it is read as an alert dialog (it asks before something
// that cannot be undone).
//
//     Dialog {
//         id: confirm
//         title: t`Delete the project?`
//         description: t`Its files go with it. This cannot be undone.`
//         alert: true
//         actions: [
//             Button { text: t`Cancel`; variant: "ghost"; onClicked: confirm.reject() },
//             Button { text: t`Delete`; color: "error"; onClicked: confirm.accept() }
//         ]
//     }
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls
import Ljos.Layout
import "look.ts" as L

Dialog {
    id: dialog

    property string description: ""
    // Asks before something that cannot be undone: only Escape or an
    // action closes it, and a reader hears an alert dialog.
    property bool alert: false
    // `sm` 384 px wide, `md` 512, `lg` 640, `xl` 768; never wider than
    // the window less a margin each side.
    property L.Size size: "md"
    default property alias content: body.data
    property alias actions: actionRow.data

    readonly property real widest: [320, 384, 512, 640, 768][L.sizes.indexOf(size)] ?? 512
    // What it grows from as it opens: a little smaller, or its own size
    // with reduced motion, where it only fades in.
    readonly property real enterScale: Motion.reduced ? 1 : Motion.enterScale
    readonly property bool zooming: !Motion.reduced
    // What it is drawn on, its title, its description and its edge. A
    // using file sets any of them; `surface` reads what it is drawn on.
    property color ground: Look.base100
    property color ink: Look.baseContent
    property color faint: Look.muted
    property color line: Look.base300
    readonly property color surface: ground
    property real radius: Look.radiusBox

    parent: Overlay.overlay
    anchors.centerIn: parent
    // A popup has no window of its own to read; what it holds does.
    width: Math.min(widest, column.Window.width - 32)
    modal: true
    focus: true
    closePolicy: alert ? Popup.CloseOnEscape : Popup.CloseOnEscape | Popup.CloseOnPressOutside
    padding: 24
    topPadding: padding
    bottomPadding: padding
    // The title's type; the description takes its family.
    font.pixelSize: 18
    font.weight: Font.DemiBold

    // The popup's node is named by its title. Its description, and an
    // alert dialog's own role, wait on ljos-ui carrying a popup's
    // Accessible properties to its node.
    Accessible.name: title
    Accessible.description: description

    enter: Transition {
        NumberAnimation { property: "opacity"; from: 0; to: 1; duration: Motion.enterPanel; easing.type: Easing.OutCubic }
        NumberAnimation { property: "scale"; from: dialog.enterScale; to: 1; duration: Motion.enterPanel; easing.type: Easing.OutCubic }
    }

    Overlay.modal: Rectangle { fill: Look.scrim }
    Overlay.modeless: Rectangle { fill: rgba(0, 0, 0, 0) }

    header: Item {}
    footer: Item {}

    background: Rectangle {
        id: plate
        radius: dialog.radius
        fill: dialog.ground
        border.width: Look.border
        border.color: dialog.line

        Rectangle {
            visible: Look.depth > 0
            z: -1
            y: 4
            width: plate.width
            height: plate.height
            radius: plate.radius
            fill: rgba(0, 0, 0, Look.dark ? 0.4 : 0.1)
        }
    }

    contentItem: Column {
        id: column
        spacing: 8

        Text {
            visible: dialog.title.length > 0
            width: column.width
            text: dialog.title
            color: dialog.ink
            font: dialog.font
            wrap: Text.WordWrap
            Accessible.ignored: true
        }
        Text {
            visible: dialog.description.length > 0
            width: column.width
            text: dialog.description
            color: dialog.faint
            font.family: dialog.font.family
            font.pixelSize: 14
            wrap: Text.WordWrap
            Accessible.ignored: true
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
