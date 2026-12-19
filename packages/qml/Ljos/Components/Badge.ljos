// A short label in one of the look's colours: a count, a state, a tag.
// A screen reader reads its text as it reads a label's.
//
//     Badge { text: t`New`; color: "primary" }
//     Badge { text: "3"; color: "error"; size: "sm" }
//     Badge { text: t`Beta`; ground: "#0e7c66"; ink: "#ffffff"; radius: 2 }
//
// What the look gives (`ground`, `ink`, `line`, `radius`, `padding`,
// `font`) a using file sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Controls
import Ljos.Layout
import "look.ts" as L

Rectangle {
    id: badge

    property string text: ""
    property L.Color color: "base"
    // Badges take `solid`, `soft`, `outline`, `dash` and `ghost`.
    property L.Variant variant: "solid"
    property L.Size size: "md"
    property string iconName: ""

    // Its fill, its text and icon, and the line of an outline or a dash:
    // the look's for the colour and variant until set.
    property color ground: variant === "solid" ? Look.fill(color)
        : variant === "soft" ? Look.soft(color)
        : variant === "ghost" ? Look.base200
        : rgba(0, 0, 0, 0)
    property color ink: variant === "solid" ? Look.content(color)
        : variant === "ghost" ? Look.baseContent
        : Look.ink(color, 4.5)
    readonly property bool lined: variant === "outline" || variant === "dash"
    property color line: lined ? ink : Look.base300
    // The space either side of the text.
    property real padding: implicitHeight * 0.4
    property font font
    font.pixelSize: L.fontSize(size) - 1
    font.weight: Font.Medium

    implicitHeight: L.badgeHeight(size)
    implicitWidth: Math.max(implicitHeight, row.width + 2 * padding)
    radius: Look.radiusSelector * 2 >= implicitHeight ? implicitHeight / 2 : Look.radiusSelector * 2
    fill: ground
    border.width: lined ? Math.max(Look.border, 1) : variant === "solid" && color === "base" ? Look.border : 0
    border.color: line
    border.dash: variant === "dash" ? L.dashes : L.solidLine

    Accessible.role: Accessible.StaticText
    Accessible.name: text

    Row {
        id: row
        anchors.centerIn: parent
        spacing: 4
        Glyph {
            visible: badge.iconName.length > 0
            name: badge.iconName
            size: L.iconSize(badge.size) - 2
            color: badge.ink
            Layout.alignment: Align.VCenter
        }
        Text {
            text: badge.text
            color: badge.ink
            font.family: badge.font.family
            font.pixelSize: badge.font.pixelSize
            font.weight: badge.font.weight
            font.italic: badge.font.italic
            Layout.alignment: Align.VCenter
        }
    }
}
