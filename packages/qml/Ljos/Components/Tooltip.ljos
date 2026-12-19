// A short note on what a control does, shown by it while the pointer
// rests on it or the keyboard is on it. shadcn's tooltip, daisyUI's
// tooltip with its colours and sides.
//
// Put it inside the control it explains; it covers the control, takes no
// presses, and shows after `delay` milliseconds:
//
//     Button {
//         iconName: "copy"; square: true; text: t`Copy`
//         Tooltip { text: t`Copy the link`; side: "bottom" }
//     }
//
// It is read as a tooltip with its text. It slides a little out from
// the control as it shows; with reduced motion it only fades.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls as C
import "look.ts" as L

Item {
    id: tip

    property string text: ""
    // Where it shows: "top", "bottom", "left" or "right" of the control.
    property string side: "top"
    property L.Color color: "neutral"
    // How long the pointer or the keyboard rests before it shows.
    property int delay: 500
    // Space between it and the control.
    property real gap: 6

    // Whether the pointer or the keyboard is on the control.
    readonly property bool hovered: hover.hovered
    readonly property bool focused: parent.activeFocus
    // Escape (or a press elsewhere) closes it, and it stays closed until
    // the pointer or the keyboard comes to the control again, as WAI-ARIA's
    // tooltip pattern has it.
    property bool dismissed: false
    // Whether it should show, and whether it does.
    readonly property bool wanted: text.length > 0 && (hovered || focused) && !dismissed
    readonly property bool shown: note.visible
    // What it is drawn on and its text. A using file sets either, or
    // its corners, padding (the sides take 4 more) and type.
    property color ground: color === "base" ? Look.base200 : Look.fill(color)
    property color ink: Look.content(color)
    property real radius: Look.radiusField
    property real padding: 6
    property font font
    font.pixelSize: 12
    // How far it comes from as it shows: a few pixels toward the control,
    // or none with reduced motion.
    readonly property real travel: Motion.reduced ? 0 : 4
    readonly property bool sliding: !Motion.reduced

    anchors.fill: parent

    onWantedChanged: {
        if (!wanted)
            note.close()
    }
    onHoveredChanged: if (hovered) dismissed = false
    onFocusedChanged: if (focused) dismissed = false

    Hover { id: hover }

    // The note never takes the keyboard, so Escape would go to the
    // control and leave it up; while it shows, Escape is its first.
    Shortcut {
        sequence: "Escape"
        enabled: note.visible
        onActivated: note.close()
    }

    Timer {
        interval: tip.delay
        running: tip.wanted && !note.visible
        onTriggered: note.open()
    }

    C.ToolTip {
        id: note
        objectName: "note"
        // How much of the way in from the control it still has to come.
        property real shift: 0

        text: tip.text
        // Closed while still wanted: by Escape or a press elsewhere.
        onClosed: if (tip.wanted) tip.dismissed = true
        width: Math.min(280, implicitWidth)
        x: tip.side === "left" ? -width - tip.gap + shift
            : tip.side === "right" ? tip.width + tip.gap - shift
            : (tip.width - width) / 2
        y: tip.side === "top" ? -height - tip.gap + shift
            : tip.side === "bottom" ? tip.height + tip.gap - shift
            : (tip.height - height) / 2
        margins: 4
        padding: tip.padding
        leftPadding: tip.padding + 4
        rightPadding: tip.padding + 4

        enter: Transition {
            NumberAnimation { property: "opacity"; from: 0; to: 1; duration: Motion.enterSmallFrequent; easing.type: Easing.OutCubic }
            NumberAnimation { property: "shift"; from: tip.travel; to: 0; duration: Motion.enterSmallFrequent; easing.type: Easing.OutCubic }
        }

        contentItem: Text {
            text: tip.text
            color: tip.ink
            font: tip.font
            wrap: Text.WordWrap
        }
        background: Rectangle {
            radius: tip.radius
            fill: tip.ground
        }
    }
}
