// One of two marks that change places when pressed, as daisyUI's swap: a
// sun and a moon, a menu and a cross. Built on AbstractButton, checkable,
// so a click, Space and a screen reader flip it and a screen reader reads a
// button, named by `text`, that is checked or not. The mark leaving turns
// away (`effect: "rotate"`) or flips over (`"flip"`) as the other fades in;
// with reduced motion neither turns, they only cross-fade.
//
//     Swap { text: t`Dark mode`; iconOff: "sun"; iconOn: "moon" }
//     Swap { text: t`Menu`; iconOff: "menu"; iconOn: "x"; effect: "flip" }
//     Swap { text: t`Sound`; textOff: t`Off`; textOn: t`On`; ink: "#c2410c"; radius: 999 }
//
// Its `ground`, `ink`, `radius` and the words' `font` a using file sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls
import "look.ts" as L

AbstractButton {
    id: swap

    // The glyphs shown off and on; or words, where no glyph is given.
    property string iconOff: ""
    property string iconOn: ""
    property string textOff: ""
    property string textOn: ""
    // "rotate", "flip" or "fade".
    property string effect: "rotate"
    property L.Color color: "base"
    property L.Size size: "md"
    // Read with its name by a screen reader.
    property string hint: ""

    property color ink: Look.ink(color, 4.5)
    // Its fill at rest, none until set; hover follows it.
    property color ground: rgba(0, 0, 0, 0)
    property real radius: Look.radiusField
    readonly property color shown: !hovered ? ground
        : ground.a > 0 ? Look.shade(ground, ink, 0.08) : Look.base200
    // Whether the marks turn as they change; with reduced motion or
    // `fade` they only cross-fade. `shownOn` is how much the on mark shows,
    // `turn` how far it has turned into place (0 there, 1 away).
    readonly property bool turning: !Motion.reduced && effect !== "fade"
    readonly property real shownOn: onMark.opacity
    readonly property real turn: progress
    property real progress: checked ? 0 : 1
    Behavior on progress {
        enabled: swap.turning
        NumberAnimation { duration: Motion.moveSmall; easing.type: Easing.OutCubic }
    }

    checkable: true
    hoverEnabled: true
    opacity: enabled ? 1 : 0.5
    font.pixelSize: L.fontSize(size)
    font.weight: Font.DemiBold
    implicitHeight: L.fieldHeight(size)
    implicitWidth: Math.max(implicitHeight, offMark.implicitWidth, onMark.implicitWidth)

    Accessible.role: Accessible.Button
    Accessible.name: text
    Accessible.description: hint
    Accessible.checkable: true
    Accessible.checked: checked

    background: Rectangle {
        radius: swap.radius
        fill: swap.shown
        Behavior on fill { ColorAnimation { duration: Motion.enterSmallFrequent } }
        Rectangle {
            anchors.fill: parent
            anchors.margins: -3
            radius: swap.radius + 3
            fill: rgba(0, 0, 0, 0)
            border.width: 2
            border.color: Look.focusRing
            visible: swap.visualFocus
        }
    }

    contentItem: Item {
        // Off: in place at progress 1, turned away at 0.
        SwapMark {
            id: offMark
            anchors.centerIn: parent
            glyph: swap.iconOff
            words: swap.textOff
            tint: swap.ink
            step: swap.size
            typeface: swap.font
            opacity: swap.checked ? 0 : 1
            rotation: swap.effect === "rotate" ? (1 - swap.progress) * 90 : 0
            xScale: swap.effect === "flip" ? Math.abs(1 - 2 * Math.min(1, (1 - swap.progress) * 2)) : 1
        }
        SwapMark {
            id: onMark
            anchors.centerIn: parent
            glyph: swap.iconOn
            words: swap.textOn
            tint: swap.ink
            step: swap.size
            typeface: swap.font
            opacity: swap.checked ? 1 : 0
            rotation: swap.effect === "rotate" ? -swap.progress * 90 : 0
            xScale: swap.effect === "flip" ? Math.abs(1 - 2 * Math.min(1, swap.progress * 2)) : 1
        }
    }

    component SwapMark: Item {
        property string glyph: ""
        property string words: ""
        property color tint: Look.baseContent
        property L.Size step: "md"
        property font typeface
        property real xScale: 1
        implicitWidth: glyph.length > 0 ? L.iconSize(step) + 8 : label.implicitWidth + 2 * L.padding(step)
        implicitHeight: glyph.length > 0 ? L.iconSize(step) : label.implicitHeight
        width: implicitWidth
        height: implicitHeight
        transform: Scale { origin.x: width / 2; xScale: xScale }
        Behavior on opacity { NumberAnimation { duration: Motion.moveSmall; easing.type: Easing.InOutCubic } }
        Glyph {
            visible: glyph.length > 0
            anchors.centerIn: parent
            name: glyph
            size: L.iconSize(step) + 4
            color: tint
        }
        Text {
            id: label
            visible: glyph.length === 0
            anchors.centerIn: parent
            text: words
            color: tint
            font.family: typeface.family
            font.pixelSize: typeface.pixelSize
            font.weight: typeface.weight
            font.italic: typeface.italic
        }
    }
}
