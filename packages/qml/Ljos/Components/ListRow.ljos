// One row of a list, as shadcn's Item: something to show first (an icon,
// an avatar, a picture), a title over a line that says more, and actions at
// the end. Built on Ljos.Controls' ItemDelegate, so it presses, hovers and
// takes the keys as a row does; `clicked` says it was chosen. A screen
// reader reads a list item named by the title and described by the line.
// Rows go in an `ItemList`, or stand alone with `variant: "outline"`.
//
//     ListRow { text: t`Ada Lovelace`; description: t`ada@example.com`
//               Avatar { name: "Ada Lovelace"; size: "sm" }
//               actions: Button { text: t`Invite`; size: "sm"; variant: "outline" } }
//
//     ListRow { text: t`Ada`; variant: "outline"; ground: "#fff8e6"; radius: 4; padding: 8; font.weight: Font.Bold }
//
// What the look gives (`ground`, `ink`, `muted`, `line`, `radius`,
// `padding`, `font`) a using file sets; its plate and what is in it are
// parts to replace (`background`, `contentItem`).
//
// DECISION: named ListRow and ItemList, not Item and List: `Item` is the
// base of every visual type and a component that shadowed it would break
// every file that imports the module.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls
import Ljos.Layout
import "look.ts" as L

ItemDelegate {
    id: row

    property string description: ""
    // "default" (plain, a tint under the pointer), "outline" (a box with the
    // look's line) or "muted" (on the raised grey).
    property string variant: "default"
    // "md", or "sm" for a dense list.
    property L.Size size: "md"
    // Whether choosing it does something; a row that only shows takes no
    // pointer tint and no focus.
    property bool interactive: true
    // What comes first: an Avatar, an Image, a Glyph; `iconName` draws a
    // glyph in a tile when nothing is put here.
    default property alias leading: leadSlot.data
    property alias actions: actionRow.data

    // Its ground, the title, the line under it and the box's line: the
    // look's until set; the pointer's tint goes over the ground.
    property color ground: variant === "muted" ? Look.base200 : Look.base100
    property color ink: Look.baseContent
    property color muted: Look.muted
    property color line: Look.base300
    property real radius: variant === "default" ? Look.radiusField : Look.radiusBox

    // The room above and below what it holds; the sides are `leftPadding`
    // and `rightPadding`.
    padding: size === "sm" ? 10 : 16
    topPadding: padding
    bottomPadding: padding
    // The title's type.
    font.pixelSize: size === "sm" ? Typography.bodySize : Typography.bodyStrongSize
    font.weight: Font.DemiBold

    readonly property real pad: topPadding
    readonly property color tint: !interactive ? rgba(0, 0, 0, 0)
        : pressed ? Look.mix(Look.base200, Look.baseContent, 0.08)
        : hovered || highlighted ? Look.base200 : rgba(0, 0, 0, 0)

    implicitWidth: 320
    implicitHeight: Math.max(column.height, leadBox.height, actionRow.height) + topPadding + bottomPadding
    hoverEnabled: interactive
    focusPolicy: interactive ? FocusPolicy.Strong : FocusPolicy.None
    // In an ItemList, rows are as wide as the list.
    Layout.fillWidth: true

    Accessible.role: Accessible.ListItem
    Accessible.name: text
    Accessible.description: description

    background: Rectangle {
        id: ground
        radius: row.radius
        fill: row.ground
        border.width: row.variant === "outline" ? Look.border : 0
        border.color: row.line

        Rectangle {
            anchors.fill: parent
            radius: ground.radius
            fill: row.tint
        }
        // The keyboard's place.
        Rectangle {
            anchors.fill: parent
            radius: ground.radius
            fill: rgba(0, 0, 0, 0)
            border.width: 2
            border.color: Look.focusRing
            visible: row.visualFocus
        }
    }

    contentItem: Item {

        Item {
            id: leadBox
            readonly property bool own: leadSlot.children.length > 0
            visible: own || row.icon.name.length > 0 || row.iconName.length > 0
            x: row.mirrored ? parent.width - width : 0
            y: (parent.height - height) / 2
            width: visible ? (own ? leadSlot.childrenRect.width : 40) : 0
            height: visible ? (own ? leadSlot.childrenRect.height : 40) : 0

            Item { id: leadSlot; width: childrenRect.width; height: childrenRect.height }
            Rectangle {
                visible: !leadBox.own
                width: 40
                height: 40
                radius: Look.radiusField
                fill: Look.base200
                border.width: Look.border
                border.color: Look.base300
                Glyph {
                    anchors.centerIn: parent
                    name: row.iconName
                    size: 20
                    color: Look.muted
                }
            }
        }

        Column {
            id: column
            readonly property real start: leadBox.visible ? leadBox.width + 12 : 0
            readonly property real end: actionRow.visible ? actionRow.width + 12 : 0
            x: row.mirrored ? end : start
            y: (parent.height - height) / 2
            width: parent.width - start - end
            spacing: 2

            Text {
                objectName: row.objectName.length > 0 ? `${row.objectName}-title` : ""
                width: parent.width
                text: row.text
                color: row.ink
                font.family: row.font.family
                font.pixelSize: row.font.pixelSize
                font.weight: row.font.weight
                font.italic: row.font.italic
                align: row.mirrored ? Text.AlignRight : Text.AlignLeft
                elide: Text.ElideRight
                Accessible.ignored: true
            }
            Text {
                objectName: row.objectName.length > 0 ? `${row.objectName}-description` : ""
                visible: text.length > 0
                width: parent.width
                text: row.description
                color: row.muted
                font.size: row.size === "sm" ? Typography.captionSize : Typography.bodySize
                align: row.mirrored ? Text.AlignRight : Text.AlignLeft
                wrap: Text.WordWrap
                maximumLineCount: 2
                elide: Text.ElideRight
                Accessible.ignored: true
            }
        }

        Row {
            id: actionRow
            visible: children.length > 0
            x: row.mirrored ? 0 : parent.width - width
            y: (parent.height - height) / 2
            spacing: 8
        }
    }
}
