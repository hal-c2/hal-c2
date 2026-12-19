// A one-line text field with its label above it, a hint or an error
// below. The label names the field for a screen reader, and an error is
// read with it; the field is marked invalid while there is one.
//
//     Input { label: t`Email`; placeholder: "you@example.com"; error: Check.email(text) }
//     Input { label: t`Name`; ground: "#fff8e7"; radius: 0; padding: 16 }
//
// What the look gives (`ground`, `ink`, `line`, `radius`, `padding`,
// `font`) a using file sets, and it can replace the field's `background`.
import Ljos.Ui
import Ljos.Core
import Ljos.Controls
import Ljos.Layout
import "look.ts" as L

Column {
    id: input

    property string label: ""
    property string hint: ""
    // Non-empty: the field is invalid, its edge turns to the error colour
    // and this text replaces the hint.
    property string error: ""
    property alias text: field.text
    property alias placeholder: field.placeholderText
    property alias echoMode: field.echoMode
    property alias readOnly: field.readOnly
    property L.Size size: "md"
    property L.Color color: "base"
    readonly property alias field: field
    // The field's fill, its text, and its edge at rest (the keyboard's
    // and an error's edges stay the look's): the look's until set.
    property color ground: Look.base100
    property color ink: Look.baseContent
    property color line: Look.mix(Look.base300, Look.baseContent, 0.25)
    // The field's corners, and the space inside it either side of the text.
    property real radius: Look.radiusField
    property real padding: L.padding(size) * 0.75
    // The type of the text; the label and the hint are set in its family.
    property font font
    font.pixelSize: L.fontSize(size)
    // The field's edge and fill, replaced whole.
    property alias background: field.background
    signal accepted()

    readonly property bool invalid: error.length > 0

    implicitWidth: 280
    spacing: 6

    Text {
        visible: input.label.length > 0
        text: input.label
        color: Look.baseContent
        font.family: input.font.family
        font.size: L.fontSize(input.size)
        font.weight: Font.Medium
        Accessible.ignored: true
    }

    TextField {
        id: field
        width: input.width
        implicitHeight: L.fieldHeight(input.size)
        leftPadding: input.padding
        rightPadding: input.padding
        font.family: input.font.family
        font.pixelSize: input.font.pixelSize
        font.weight: input.font.weight
        font.italic: input.font.italic
        color: input.ink
        placeholderTextColor: Look.muted
        enabled: input.enabled
        onAccepted: input.accepted()

        Accessible.name: input.label
        Accessible.description: input.invalid ? input.error : input.hint

        background: Rectangle {
            radius: input.radius
            fill: input.ground
            border.width: field.activeFocus ? 2 : Look.border
            border.color: input.invalid ? Look.ink("error", 3)
                : field.activeFocus ? (input.color === "base" ? Look.focusRing : Look.ink(input.color, 3))
                : input.line
        }
    }

    Text {
        visible: input.invalid || input.hint.length > 0
        width: input.width
        text: input.invalid ? input.error : input.hint
        color: input.invalid ? Look.ink("error", 4.5) : Look.muted
        font.family: input.font.family
        font.size: L.fontSize(input.size) - 1
        wrap: Text.WordWrap
        Accessible.ignored: true
    }
}
