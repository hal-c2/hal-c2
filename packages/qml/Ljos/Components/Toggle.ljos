// A button that stays pressed until pressed again, as shadcn's toggle: a
// star on, a star off. Built on AbstractButton, checkable, so a click, Space and a
// screen reader flip it and a screen reader reads a button that is checked
// or not. Its ground fades in when it goes on (with reduced motion too: a
// fade does not move). ToggleGroup sets a row of them.
//
//     Toggle { text: t`Favourite`; iconName: "star"; square: true }
//     Toggle { text: t`Wrap`; variant: "outline"; checked: true }
//     Toggle { text: t`Bold`; ground: "#0e7c66"; ink: "#ffffff"; radius: 999 }
//
// Its ground when on, `ink`, `line`, `radius`, `padding` and `font` a
// using file sets; the plate and the content are parts (`background`,
// `contentItem`).
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls
import Ljos.Layout
import "look.ts" as L

AbstractButton {
    id: toggle

    // The colour it takes when on; `base` is a grey ground under the text.
    property L.Color color: "base"
    // "ghost" (no edge, as shadcn's default) or "outline".
    property string variant: "ghost"
    property L.Size size: "md"
    property string iconName: ""
    // Square, for a toggle with an icon and no text shown (give it `text`
    // anyway: a screen reader reads that).
    property bool square: false
    // Read with its name by a screen reader.
    property string hint: ""
    // Read as one choice of several (a ToggleGroup that takes one).
    property bool choice: false
    // Its place in a joined row (ToggleGroup, Join), and whether the row
    // stands up.
    property L.Joint joint: ""
    property bool jointVertical: false

    // Its ground when on, its text and icon (the colour's content while on,
    // until set), and the outline's line.
    property color ground: color === "base" ? Look.mix(Look.base100, Look.baseContent, 0.12) : Look.fill(color)
    readonly property color onGround: ground
    property color ink: checked && color !== "base" ? Look.content(color) : Look.baseContent
    property color line: Look.mix(Look.base300, Look.baseContent, 0.25)
    property real radius: Look.radiusField
    // How far the on ground shows, 0 to 1: it fades in and out.
    readonly property real shownOn: on.opacity

    checkable: true
    hoverEnabled: true
    opacity: enabled ? 1 : 0.5
    // The space either side of the content; the height is the size's.
    padding: L.padding(size) * 0.75
    font.pixelSize: L.fontSize(size)
    font.weight: Font.Medium
    implicitHeight: L.fieldHeight(size)
    implicitWidth: square ? implicitHeight
        : Math.max(implicitHeight, row.implicitWidth + leftPadding + rightPadding)

    Accessible.role: choice ? Accessible.RadioButton : Accessible.Button
    Accessible.name: text
    Accessible.description: hint
    Accessible.checkable: true
    Accessible.checked: checked

    scale: pressed ? Motion.pressScale : 1
    PressBehavior on scale {}

    background: Rectangle {
        id: plate
        readonly property real r: toggle.radius
        topLeftRadius: L.jointRadius(toggle.joint, toggle.jointVertical, "topLeft", r)
        topRightRadius: L.jointRadius(toggle.joint, toggle.jointVertical, "topRight", r)
        bottomLeftRadius: L.jointRadius(toggle.joint, toggle.jointVertical, "bottomLeft", r)
        bottomRightRadius: L.jointRadius(toggle.joint, toggle.jointVertical, "bottomRight", r)
        fill: toggle.hovered && !toggle.checked ? Look.base200 : rgba(0, 0, 0, 0)
        border.width: toggle.variant === "outline" ? Math.max(Look.border, 1) : 0
        border.color: toggle.line
        Behavior on fill { ColorAnimation { duration: Motion.enterSmallFrequent } }

        Rectangle {
            id: on
            anchors.fill: parent
            // Inside the outline, so a joined row keeps its seams.
            anchors.margins: plate.border.width
            topLeftRadius: plate.topLeftRadius
            topRightRadius: plate.topRightRadius
            bottomLeftRadius: plate.bottomLeftRadius
            bottomRightRadius: plate.bottomRightRadius
            fill: toggle.ground
            opacity: toggle.checked ? 1 : 0
            Behavior on opacity { NumberAnimation { duration: Motion.enterSmallFrequent; easing.type: Easing.OutCubic } }
        }
        Rectangle {
            anchors.fill: parent
            anchors.margins: -3
            radius: plate.r + 3
            fill: rgba(0, 0, 0, 0)
            border.width: 2
            border.color: Look.focusRing
            visible: toggle.visualFocus
            z: 1
        }
    }

    contentItem: Item {
        implicitWidth: row.implicitWidth
        implicitHeight: row.implicitHeight
        Row {
            id: row
            anchors.centerIn: parent
            spacing: L.padding(toggle.size) / 2
            Glyph {
                visible: toggle.iconName.length > 0
                name: toggle.iconName
                size: L.iconSize(toggle.size)
                color: toggle.ink
                Layout.alignment: Align.VCenter
            }
            Text {
                visible: !toggle.square && toggle.text.length > 0
                text: toggle.text
                color: toggle.ink
                font.family: toggle.font.family
                font.pixelSize: toggle.font.pixelSize
                font.weight: toggle.font.weight
                font.italic: toggle.font.italic
                Layout.alignment: Align.VCenter
            }
        }
    }
}
