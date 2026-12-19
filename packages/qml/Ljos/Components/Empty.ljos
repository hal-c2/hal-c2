// What a view shows where it has nothing to show yet, as shadcn's Empty:
// an icon in a tile, a title, a line or two that says why, and at most two
// actions, the main one filled. Built on Ljos.Controls' EmptyState, which
// keeps the behaviour (the `status`, the signals); this only draws it.
// `status` is "empty", "loading" (a Spinner, which breathes with reduced
// motion) or "error" (a warning icon). A screen reader reads a group named
// by the title, with the title a heading.
//
//     Empty {
//         iconName: "inbox"; title: t`No messages`
//         description: t`New mail lands here.`
//         actionText: t`Compose`; onActionTriggered: compose()
//     }
//     Empty { title: t`No files`; bordered: true; ground: "#fff8e6"; radius: 4; font.weight: Font.Bold }
//
// What the look gives (`ground`, `ink`, `muted`, `line`, `radius`,
// `padding`, `font`) a using file sets, and its well and what is in it are
// parts to replace (`background`, `contentItem`).
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Layout
import Ljos.Controls as C
import "look.ts" as L

C.EmptyState {
    id: empty

    // The main action's colour.
    property L.Color color: "primary"
    // Inside a dashed well, as shadcn's outlined Empty: a box with the
    // look's line in dashes around it.
    property bool bordered: false

    // The well's ground and its dashed line (with `bordered`), the
    // title's colour and the line's under it: the look's until set.
    property color ground: Look.base100
    property color line: Look.base300
    property color ink: Look.baseContent
    property color muted: Look.muted
    // The well's corners.
    property real radius: Look.radiusBox

    readonly property bool loading: status === "loading"

    padding: bordered ? 32 : 0
    // The title's type.
    font.pixelSize: Typography.subtitleSize
    font.weight: Font.DemiBold

    Accessible.role: Accessible.Grouping
    Accessible.name: title

    background: Rectangle {
        visible: empty.bordered
        radius: empty.radius
        fill: empty.ground
        border.width: Math.max(Look.border, 1)
        border.color: empty.line
        border.dash: L.dashes
    }

    contentItem: Component {
        Item {
            implicitWidth: Math.max(tile.width,
                                    title.text.length > 0 ? Math.min(title.implicitWidth, empty.maximumTextWidth) : 0,
                                    description.text.length > 0 ? Math.min(description.implicitWidth, empty.maximumTextWidth) : 0,
                                    actions.visible ? actions.width : 0)
            implicitHeight: column.height

            Column {
                id: column
                width: parent.width
                spacing: 8

                Rectangle {
                    id: tile
                    objectName: "tile"
                    Layout.alignment: Align.HCenter
                    width: 48
                    height: 48
                    radius: Look.radiusBox
                    // A well in the page, not a raised part: it reads as a
                    // mark, not as something to press.
                    fill: Look.base200
                    border.width: Look.border
                    border.color: Look.base300

                    Glyph {
                        visible: !empty.loading
                        anchors.centerIn: parent
                        name: empty.status === "error" ? "circle-alert" : empty.iconName
                        size: 24
                        color: empty.status === "error" ? Look.ink("warning", 3) : Look.muted
                    }
                    Spinner {
                        objectName: empty.objectName.length > 0 ? `${empty.objectName}-spinner` : ""
                        visible: empty.loading
                        running: empty.loading && empty.visible
                        anchors.centerIn: parent
                        size: "md"
                    }
                }

                Item { width: 1; height: 4 }

                Text {
                    id: title
                    objectName: "title"
                    visible: text.length > 0
                    Layout.alignment: Align.HCenter
                    width: Math.min(implicitWidth, empty.maximumTextWidth, column.width)
                    text: empty.title
                    color: empty.ink
                    font.family: empty.font.family
                    font.pixelSize: empty.font.pixelSize
                    font.weight: empty.font.weight
                    font.italic: empty.font.italic
                    align: Text.AlignHCenter
                    elide: Text.ElideRight
                    Accessible.role: Accessible.Heading
                    Accessible.name: text
                }

                Text {
                    id: description
                    objectName: "description"
                    visible: text.length > 0
                    Layout.alignment: Align.HCenter
                    width: Math.min(implicitWidth, empty.maximumTextWidth, column.width)
                    text: empty.description
                    color: empty.muted
                    font.size: Typography.bodySize
                    align: Text.AlignHCenter
                    wrap: Text.WordWrap
                    maximumLineCount: 2
                    elide: Text.ElideRight
                    Accessible.role: Accessible.StaticText
                    Accessible.name: text
                }

                Item { width: 1; height: 8; visible: actions.visible }

                Row {
                    id: actions
                    Layout.alignment: Align.HCenter
                    visible: empty.actionText.length > 0 || empty.secondaryActionText.length > 0
                    spacing: 8

                    Button {
                        objectName: empty.objectName.length > 0 ? `${empty.objectName}-action` : ""
                        visible: empty.actionText.length > 0
                        text: empty.actionText
                        color: empty.color
                        onClicked: empty.actionTriggered()
                    }
                    Button {
                        objectName: empty.objectName.length > 0 ? `${empty.objectName}-secondary` : ""
                        visible: empty.secondaryActionText.length > 0
                        text: empty.secondaryActionText
                        variant: "outline"
                        onClicked: empty.secondaryActionTriggered()
                    }
                }
            }
        }
    }
}
