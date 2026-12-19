// A text field with things fixed at its start and end inside the one
// frame, as shadcn's input group and daisyUI's input with a label inside:
// a glyph, a word ("https://", "kg"), or buttons put in it. The label above
// names the field for a screen reader and the words at its ends are read
// with the hint, so "kg" is not lost. The frame takes the focus ring
// while the field has the keyboard; the edge's colour fades, nothing moves.
//
//     InputGroup { label: t`Search`; startIcon: "search"; placeholder: t`Find a file` }
//     InputGroup { label: t`Site`; prefix: "https://"; suffix: ".com" }
//     InputGroup { label: t`Link`; text: url; Button { text: t`Copy`; iconName: "copy"; square: true; variant: "ghost"; size: "sm" } }
//     InputGroup { label: t`Price`; prefix: "$"; ground: "#fff8e6"; radius: 999; padding: 18 }
//
// What the look gives (`ground`, `ink`, `line`, `muted`, `radius`,
// `padding`, `font`) a using file sets; the focus and error edges stay.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls
import Ljos.Layout
import "look.ts" as L

Column {
    id: group

    property string label: ""
    property string hint: ""
    // Non-empty: the field is invalid, its edge turns to the error colour
    // and this text replaces the hint.
    property string error: ""
    // Glyphs and words fixed at the start and the end.
    property string startIcon: ""
    property string endIcon: ""
    property string prefix: ""
    property string suffix: ""
    property alias text: field.text
    property alias placeholder: field.placeholderText
    property alias echoMode: field.echoMode
    property alias readOnly: field.readOnly
    property L.Size size: "md"
    property L.Color color: "base"
    // Buttons and other things put at the end, inside the frame.
    default property alias actions: ends.data
    readonly property alias field: field
    // The frame's fill, the typed text, the edge at rest, and the glyphs
    // and words at the ends: the look's until set. Focus and an error
    // still take the edge.
    property color ground: Look.base100
    property color ink: Look.baseContent
    property color line: Look.mix(Look.base300, Look.baseContent, 0.25)
    property color muted: Look.muted
    property real radius: Look.radiusField
    // The space between the frame's edge and what is in it.
    property real padding: L.padding(size) * 0.75
    property font font
    font.pixelSize: L.fontSize(size)
    // The frame's edge, as it is now (it fades to the focus colour).
    readonly property color edge: frame.border.color
    signal accepted()

    readonly property bool invalid: error.length > 0
    readonly property string spoken: [prefix.length > 0 ? t`Starts with ${prefix}` : "",
        suffix.length > 0 ? t`Ends with ${suffix}` : "", invalid ? error : hint]
        .filter((s: string) => s.length > 0).join(". ")

    implicitWidth: 280
    spacing: 6

    Text {
        visible: group.label.length > 0
        text: group.label
        color: Look.baseContent
        font.size: L.fontSize(group.size)
        font.weight: Font.Medium
        Accessible.ignored: true
    }

    Rectangle {
        id: frame
        width: group.width
        height: L.fieldHeight(group.size)
        radius: group.radius
        fill: group.ground
        border.width: field.activeFocus ? 2 : Math.max(Look.border, 1)
        border.color: group.invalid ? Look.ink("error", 3)
            : field.activeFocus ? (group.color === "base" ? Look.focusRing : Look.ink(group.color, 3))
            : group.line
        Behavior on border.color { ColorAnimation { duration: Motion.enterSmallFrequent } }

        Row {
            id: line
            anchors.fill: parent
            anchors.leftMargin: group.padding
            anchors.rightMargin: ends.children.length > 0 ? 4 : group.padding
            spacing: L.padding(group.size) / 2

            Glyph {
                id: lead
                visible: group.startIcon.length > 0
                name: group.startIcon
                size: L.iconSize(group.size)
                color: group.muted
                Layout.alignment: Align.VCenter
            }
            Text {
                id: prefixText
                visible: group.prefix.length > 0
                text: group.prefix
                color: group.muted
                font.family: group.font.family
                font.pixelSize: group.font.pixelSize
                font.weight: group.font.weight
                font.italic: group.font.italic
                Layout.alignment: Align.VCenter
                Accessible.ignored: true
            }
            TextField {
                id: field
                // What is left of the line once the things at its ends
                // (and a gap after each) have their room.
                readonly property list<real> others: [lead.visible ? lead.width : -1,
                    prefixText.visible ? prefixText.width : -1, suffixText.visible ? suffixText.width : -1,
                    trail.visible ? trail.width : -1, ends.children.length > 0 ? ends.width : -1]
                    .filter((w: number) => w >= 0)
                width: line.width - others.reduce((a: number, b: number) => a + b + line.spacing, 0)
                height: line.height
                leftPadding: 0
                rightPadding: 0
                font.family: group.font.family
                font.pixelSize: group.font.pixelSize
                font.weight: group.font.weight
                font.italic: group.font.italic
                color: group.ink
                placeholderTextColor: group.muted
                enabled: group.enabled
                onAccepted: group.accepted()
                background: Item {}
                Layout.alignment: Align.VCenter

                Accessible.name: group.label
                Accessible.description: group.spoken
            }
            Text {
                id: suffixText
                visible: group.suffix.length > 0
                text: group.suffix
                color: group.muted
                font.family: group.font.family
                font.pixelSize: group.font.pixelSize
                font.weight: group.font.weight
                font.italic: group.font.italic
                Layout.alignment: Align.VCenter
                Accessible.ignored: true
            }
            Glyph {
                id: trail
                visible: group.endIcon.length > 0
                name: group.endIcon
                size: L.iconSize(group.size)
                color: group.muted
                Layout.alignment: Align.VCenter
            }
            Row {
                id: ends
                spacing: 2
                Layout.alignment: Align.VCenter
            }
        }
    }

    Text {
        visible: group.invalid || group.hint.length > 0
        width: group.width
        text: group.invalid ? group.error : group.hint
        color: group.invalid ? Look.ink("error", 4.5) : Look.muted
        font.size: L.fontSize(group.size) - 1
        wrap: Text.WordWrap
        Accessible.ignored: true
    }
}
