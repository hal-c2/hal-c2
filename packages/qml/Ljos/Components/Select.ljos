// A choice of one from a list, with its label above it and a hint or an
// error below, as Input has. Built on ComboBox, so the arrow keys, Space,
// Return and Escape work it, its list opens upward where there is no room
// below, and a screen reader reads it as a combo box named by its label.
//
//     Select { label: t`Country`; model: ["Iceland", "Norway"]; onActivated: (i) => pick(i) }
//     Select { label: t`Size`; model: sizes; size: "sm"; ghost: true }
//     Select { label: t`Plan`; model: plans; ground: "#fff8e7"; radius: 0 }
//
// What the look gives (`ground`, `ink`, `faint`, `line`, `radius`,
// `padding`, `font`) a using file sets, and it can replace the box's
// `background`, `contentItem`, `indicator` and list `delegate`.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls
import Ljos.Layout
import "look.ts" as L

Column {
    id: select

    property string label: ""
    property string hint: ""
    // Non-empty: the select is invalid, its edge turns to the error colour
    // and this text replaces the hint.
    property string error: ""
    property alias model: box.model
    property alias currentIndex: box.currentIndex
    readonly property alias currentText: box.currentText
    property alias textRole: box.textRole
    // Shown while nothing is chosen (currentIndex -1).
    property string placeholder: ""
    property L.Size size: "md"
    // The colour of its edge while it has the keyboard.
    property L.Color color: "base"
    // daisyUI's `select-ghost`: no edge or ground until it is hovered or
    // has the keyboard.
    property bool ghost: false
    readonly property alias box: box
    // The box's fill at rest (hover follows it), its text, the placeholder
    // and the arrow, and its edge at rest: the look's until set.
    property color ground: Look.base100
    readonly property color hoverGround: Look.mix(ground, Look.base200, 0.6)
    property color ink: Look.baseContent
    property color faint: Look.muted
    property color line: Look.mix(Look.base300, Look.baseContent, 0.25)
    // The box's corners, and the space before the text and after the arrow.
    property real radius: Look.radiusField
    property real padding: L.padding(size) * 0.75
    // The type of the chosen text; the label and the hint are set in its
    // family.
    property font font
    font.pixelSize: L.fontSize(size)
    // The box's parts, and a row of its list, replaced whole.
    property alias background: box.background
    property alias contentItem: box.contentItem
    property alias indicator: box.indicator
    property alias delegate: box.delegate
    signal activated(index: int)

    readonly property bool invalid: error.length > 0

    implicitWidth: 280
    spacing: 6

    Text {
        visible: select.label.length > 0
        text: select.label
        color: Look.baseContent
        font.family: select.font.family
        font.size: L.fontSize(select.size)
        font.weight: Font.Medium
        Accessible.ignored: true
    }

    ComboBox {
        id: box
        width: select.width
        implicitHeight: L.fieldHeight(select.size)
        leftPadding: select.padding
        rightPadding: select.padding + L.iconSize(select.size) + 4
        font.family: select.font.family
        font.pixelSize: select.font.pixelSize
        font.weight: select.font.weight
        font.italic: select.font.italic
        displayText: currentIndex < 0 && select.placeholder.length > 0 ? select.placeholder : currentText
        enabled: select.enabled
        onActivated: (index: int) => select.activated(index)

        Accessible.name: select.label
        Accessible.description: select.invalid ? select.error : select.hint

        // Not editable (typing to filter is Combobox's), so its row is a
        // label, muted while it is the placeholder.
        contentItem: Text {
            text: box.displayText
            color: box.currentIndex < 0 ? select.faint : select.ink
            font.family: select.font.family
            font.pixelSize: select.font.pixelSize
            font.weight: select.font.weight
            font.italic: select.font.italic
            elide: Text.ElideRight
            verticalAlignment: Text.AlignVCenter
            Accessible.ignored: true
        }

        indicator: Glyph {
            x: box.width - width - select.padding
            y: (box.height - height) / 2
            name: "chevron-down"
            size: L.iconSize(select.size)
            color: select.faint
            // Turns over while the list is open. With reduced motion it
            // stays as it is: the list opening already says so, and a
            // turning mark is movement with nothing to tell.
            rotation: box.popup.visible && !Motion.reduced ? 180 : 0
            Behavior on rotation { NumberAnimation { duration: Motion.moveSmallFrequent; easing.type: Easing.InOutCubic } }
        }

        background: Rectangle {
            readonly property bool lit: box.activeFocus || box.popup.visible
            radius: select.radius
            fill: select.ghost && !lit && !box.hovered ? rgba(0, 0, 0, 0)
                : box.hovered && !lit ? select.hoverGround
                : select.ground
            border.width: select.ghost && !lit && !select.invalid ? 0 : lit ? 2 : Look.border
            border.color: select.invalid ? Look.ink("error", 3)
                : lit ? (select.color === "base" ? Look.focusRing : Look.ink(select.color, 3))
                : select.line
            Behavior on fill { ColorAnimation { duration: Motion.enterSmallFrequent } }
        }
    }

    Text {
        visible: select.invalid || select.hint.length > 0
        width: select.width
        text: select.invalid ? select.error : select.hint
        color: select.invalid ? Look.ink("error", 4.5) : Look.muted
        font.family: select.font.family
        font.size: L.fontSize(select.size) - 1
        wrap: Text.WordWrap
        Accessible.ignored: true
    }
}
