// Several lines of text, with a label, a hint or an error, as Input has.
//
//     Textarea { label: t`Message`; rows: 4 }
//     Textarea { label: t`Note`; ground: "#fff8e7"; radius: 0; padding: 16 }
//
// What the look gives (`ground`, `ink`, `line`, `radius`, `padding`,
// `font`) a using file sets, and it can replace the field's `background`.
import Ljos.Ui
import Ljos.Core
import Ljos.Controls
import Ljos.Layout
import "look.ts" as L

Column {
    id: area

    property string label: ""
    property string hint: ""
    property string error: ""
    property alias text: field.text
    property alias placeholder: field.placeholderText
    property alias readOnly: field.readOnly
    property L.Size size: "md"
    // The colour of its edge while it has the keyboard.
    property L.Color color: "base"
    // How many lines it is high before it scrolls.
    property int rows: 3
    readonly property alias field: field
    // The field's fill, its text, and its edge at rest (the keyboard's
    // and an error's edges stay the look's): the look's until set.
    property color ground: Look.base100
    property color ink: Look.baseContent
    property color line: Look.mix(Look.base300, Look.baseContent, 0.25)
    // The field's corners, and the space inside it either side of the text.
    property real radius: Look.radiusField
    property real padding: L.padding(size) * 0.6
    // The type of the text; the label and the hint are set in its family.
    property font font
    font.pixelSize: L.fontSize(size)
    // The field's edge and fill, replaced whole.
    property alias background: field.background

    readonly property bool invalid: error.length > 0

    implicitWidth: 320
    spacing: 6

    Text {
        visible: area.label.length > 0
        text: area.label
        color: Look.baseContent
        font.family: area.font.family
        font.size: L.fontSize(area.size)
        font.weight: Font.Medium
        Accessible.ignored: true
    }

    TextArea {
        id: field
        width: area.width
        implicitHeight: area.rows * area.font.pixelSize * 1.5 + topPadding + bottomPadding
        padding: area.padding
        font.family: area.font.family
        font.pixelSize: area.font.pixelSize
        font.weight: area.font.weight
        font.italic: area.font.italic
        color: area.ink
        placeholderTextColor: Look.muted
        wrapMode: TextEdit.Wrap

        Accessible.name: area.label
        Accessible.description: area.invalid ? area.error : area.hint

        background: Rectangle {
            radius: area.radius
            fill: area.ground
            border.width: field.activeFocus ? 2 : Look.border
            border.color: area.invalid ? Look.ink("error", 3)
                : field.activeFocus ? (area.color === "base" ? Look.focusRing : Look.ink(area.color, 3))
                : area.line
        }
    }

    Text {
        visible: area.invalid || area.hint.length > 0
        width: area.width
        text: area.invalid ? area.error : area.hint
        color: area.invalid ? Look.ink("error", 4.5) : Look.muted
        font.family: area.font.family
        font.size: L.fontSize(area.size) - 1
        wrap: Text.WordWrap
        Accessible.ignored: true
    }
}
