// One figure and what it is, as daisyUI's stat: a title over a large
// value, a line under it, an icon at its end and actions below. A screen
// reader reads a group named by the title, the value and the line in it.
// Several side by side go in `Stats`.
//
//     Stat { title: t`Downloads`; value: "31K"; description: t`Jan 1st – Feb 1st` }
//     Stat { title: t`New users`; value: "4,200"; description: t`↗︎ 400 (22%)`; color: "success"; iconName: "users" }
//     Stat { title: t`Revenue`; value: "$9K"; ink: "#0e7c66"; padding: 12; font.pixelSize: 56 }
//
// What the look gives (`ink`, `muted`, `padding`, `font`) a using file
// sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Layout
import "look.ts" as L

Item {
    id: stat

    property string title: ""
    property string value: ""
    property string description: ""
    // The value's colour, and the line's when `trend` is set: `base` draws
    // them in the text's colour.
    property L.Color color: "base"
    // A Lucide icon's name, drawn at the end in the stat's colour.
    property string iconName: ""
    // Whether the description says how the figure moved, and so takes the
    // stat's colour as well.
    property bool trend: false
    // `sm` for a dense row, `lg` for a figure that leads a page.
    property L.Size size: "md"
    // Room between its edge and what it holds.
    property real padding: 24
    default property alias actions: actionRow.data

    // The value's colour (and the line's with `trend`), and the title's
    // and the line's: the look's until set.
    property color ink: Look.ink(color, 4.5)
    property color muted: Look.muted
    readonly property real valueSize: [20, 24, 32, 40, 48][L.sizes.indexOf(size)] ?? 32
    // The title's and the line's: the size's text size, so they stay
    // legible where a page draws the stat a little smaller.
    readonly property real textSize: L.fontSize(size)
    // The value's type: its size is the size's until set.
    property font font
    font.pixelSize: valueSize
    font.weight: Font.Bold

    readonly property color valueInk: ink

    implicitWidth: Math.max(160, Math.min(320, Math.max(titleText.implicitWidth, valueText.implicitWidth,
                                                       descriptionText.implicitWidth, actionRow.width))
                                 + (glyph.visible ? glyph.width + 16 : 0) + 2 * padding)
    implicitHeight: Math.max(column.height, glyph.visible ? glyph.height : 0) + 2 * padding

    // In `Stats`, stats share out the box's width.
    Layout.fillWidth: true

    Accessible.role: Accessible.Grouping
    Accessible.name: title

    Column {
        id: column
        x: stat.LayoutMirroring.enabled && glyph.visible ? stat.padding + glyph.width + 16 : stat.padding
        y: stat.padding
        width: stat.width - 2 * stat.padding - (glyph.visible ? glyph.width + 16 : 0)
        spacing: 4

        Text {
            id: titleText
            objectName: stat.objectName.length > 0 ? `${stat.objectName}-title` : ""
            visible: stat.title.length > 0
            width: parent.width
            text: stat.title
            color: stat.muted
            font.pixelSize: stat.textSize
            wrap: Text.WordWrap
            Accessible.ignored: true
        }
        Text {
            id: valueText
            objectName: stat.objectName.length > 0 ? `${stat.objectName}-value` : ""
            width: parent.width
            text: stat.value
            color: stat.ink
            font.family: stat.font.family
            font.pixelSize: stat.font.pixelSize
            font.weight: stat.font.weight
            font.italic: stat.font.italic
            elide: Text.ElideRight
            Accessible.role: Accessible.StaticText
            Accessible.name: text
        }
        Text {
            id: descriptionText
            objectName: stat.objectName.length > 0 ? `${stat.objectName}-description` : ""
            visible: stat.description.length > 0
            width: parent.width
            text: stat.description
            color: stat.trend ? stat.ink : stat.muted
            font.pixelSize: stat.textSize
            wrap: Text.WordWrap
            Accessible.role: Accessible.StaticText
            Accessible.name: text
        }
        Row {
            id: actionRow
            spacing: 8
            visible: children.length > 0
        }
    }

    Glyph {
        id: glyph
        visible: stat.iconName.length > 0
        name: stat.iconName
        size: 32
        color: stat.color === "base" ? Look.muted : Look.ink(stat.color, 3)
        x: stat.LayoutMirroring.enabled ? stat.padding : stat.width - stat.padding - width
        y: stat.padding + 4
    }
}
