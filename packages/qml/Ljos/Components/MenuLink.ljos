// A link of a Menu or a Sidebar: an icon, its text and a count or a badge
// at its end, lit where it is the page you are on (`current`). daisyUI's
// menu item (`menu-active`), shadcn's sidebar menu button.
//
// The Menu it is in sets its size and whether it is `compact` (only its
// icon, as a collapsed Sidebar draws it; its text is still what a screen
// reader reads, and a tooltip shows it).
//
//     MenuLink { text: t`Inbox`; iconName: "inbox"; current: true; trailing: "12" }
//     MenuLink { text: t`Drafts`; ground: "#fff4d6"; ink: "#7a4b00"; radius: 999; padding: 16 }
//
// What the look gives (`ground`, `ink`, `radius`, `padding`, `font`) a
// using file sets; hover and press follow the colours set.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls as C
import Ljos.Layout
import "look.ts" as L

C.AbstractButton {
    id: link

    // A Lucide icon's name, drawn before the text.
    property string iconName: ""
    // The page this link leads to is the one shown.
    property bool current: false
    // The colour a current link is filled with; `base` lights it with a
    // faint tint, as shadcn's sidebar does.
    property L.Color color: "base"
    // A short text at the end: a count, a key.
    property string trailing: ""
    property L.Size size: "md"
    // Only the icon, its text in a tooltip.
    property bool compact: false
    // Laid out in a column (as wide as it), or along a row.
    property bool vertical: true
    // The Menu, Sidebar or group it is in sets the above.
    readonly property bool inMenu: true

    // Its fill and its text and icon: lit while current, bare otherwise,
    // until set. Hover and press tint what is set with its ink.
    property color ground: current
        ? (color === "base" ? Look.mix(Look.base200, Look.baseContent, 0.1) : Look.fill(color))
        : rgba(0, 0, 0, 0)
    property color ink: current ? Look.content(color) : Look.baseContent
    property real radius: Look.radiusField
    readonly property color shown: current ? ground
        : pressed ? (ground.a === 0 ? rgba(ink.r, ink.g, ink.b, 0.12) : Look.shade(ground, ink, 0.12))
        : hovered ? (ground.a === 0 ? rgba(ink.r, ink.g, ink.b, 0.07) : Look.shade(ground, ink, 0.07))
        : ground
    // The space at its start and end, and between its icon and text.
    padding: L.padding(size) * 0.75
    topPadding: 0
    bottomPadding: 0
    readonly property real step: leftPadding
    font.pixelSize: L.fontSize(size)
    font.weight: current ? Font.DemiBold : Font.Normal

    hoverEnabled: true
    opacity: enabled ? 1 : 0.5
    implicitHeight: L.fieldHeight(size)
    readonly property real iconPart: iconName.length > 0 ? L.iconSize(size) + step : 0
    readonly property real endPart: trailing.length > 0 ? end.implicitWidth + step : 0
    implicitWidth: compact ? implicitHeight : leftPadding + rightPadding + iconPart + label.implicitWidth + endPart
    Layout.fillWidth: vertical && !compact

    Accessible.role: Accessible.Link
    Accessible.name: text
    Accessible.description: trailing
    Accessible.selectable: true
    Accessible.selected: current

    C.ToolTip.visible: compact && (hovered || visualFocus)
    C.ToolTip.text: text
    C.ToolTip.delay: 300

    background: Rectangle {
        radius: link.radius
        fill: link.shown
        Behavior on fill { ColorAnimation { duration: Motion.enterSmallFrequent } }

        Rectangle {
            anchors.fill: parent
            anchors.margins: -2
            radius: link.radius + 2
            fill: rgba(0, 0, 0, 0)
            border.width: 2
            border.color: Look.focusRing
            visible: link.visualFocus
        }
    }

    contentItem: Item {
        Row {
            id: line
            x: link.compact ? (parent.width - width) / 2 : 0
            height: parent.height
            spacing: link.step

            Glyph {
                visible: link.iconName.length > 0
                name: link.iconName
                size: L.iconSize(link.size)
                color: link.ink
                Layout.alignment: Align.VCenter
            }
            Text {
                id: label
                visible: !link.compact
                width: Math.max(0, Math.min(implicitWidth, link.width - link.leftPadding - link.rightPadding - link.iconPart - link.endPart))
                text: link.text
                color: link.ink
                font.family: link.font.family
                font.pixelSize: link.font.pixelSize
                font.weight: link.font.weight
                font.italic: link.font.italic
                elide: Text.ElideRight
                Accessible.ignored: true
                Layout.alignment: Align.VCenter
            }
        }
        Text {
            id: end
            visible: !link.compact && link.trailing.length > 0
            x: parent.width - width
            anchors.verticalCenter: parent.verticalCenter
            text: link.trailing
            color: link.current ? link.ink : Look.muted
            font.family: link.font.family
            font.pixelSize: link.font.pixelSize - 1
            Accessible.ignored: true
        }
    }
}
