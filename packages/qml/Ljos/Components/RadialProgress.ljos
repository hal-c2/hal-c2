// How far something is, as a ring that fills clockwise from the top with
// the value written in its middle, as daisyUI's radial-progress. Built on
// ProgressBar, so a screen reader reads a progress indicator with its value
// and range. The ring eases to a new value; with reduced motion it does not
// sweep round, the part that changes fades in or out where it is.
//
//     RadialProgress { value: 0.7; label: t`Storage used` }
//     RadialProgress { value: 0.25; side: 120; thickness: 6; color: "success" }
//     RadialProgress { value: 0.5; ink: "#0e7c66"; track: "#d7efe9"; font.pixelSize: 22 }
//
// Its ring (`ink`), `track`, the value's `valueInk` and `font` a using file
// sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls
import "look.ts" as L

ProgressBar {
    id: ring

    // What a screen reader calls it.
    property string label: ""
    property L.Color color: "base"
    // How wide the ring is, and how thick its line.
    property real side: 80
    property real thickness: Math.max(4, Math.round(side / 10))
    // Whether the value is written in the middle.
    property bool showsValue: true

    // A line on the base: 3:1 against it in every theme.
    property color ink: color === "base" ? Look.baseContent : Look.ink(color, 3)
    readonly property color mark: ink
    property color track: Look.mix(Look.base100, ink, 0.2)
    // The value written in the middle.
    property color valueInk: Look.baseContent
    // How it shows a change of value, as Progress: it eases, or with
    // reduced motion the part that changes fades. `shown` is how much of
    // the ring is filled now, 0 to 1.
    readonly property bool easing: !Motion.reduced
    readonly property real shown: easing ? eased : position
    readonly property bool grows: position > settled
    readonly property real fade: position === settled ? 1 : grows ? changing.opacity : 1 - changing.opacity
    readonly property string valueText: `${Math.round(position * 100)}%`

    property real eased: position
    Behavior on eased {
        enabled: ring.easing
        NumberAnimation { duration: Motion.movePanel; easing.type: Easing.OutCubic }
    }
    // Set by hand, never bound, so it keeps the old value while the new
    // one fades in.
    property real settled: 0
    onEasingChanged: settled = position
    onPositionChanged: {
        if (easing) {
            settled = position
        } else {
            fader.restart()
        }
    }
    NumberAnimation {
        id: fader
        target: changing
        property: "opacity"
        from: ring.grows ? 0 : 1
        to: ring.grows ? 1 : 0
        duration: Motion.moveSmall
        easing.type: Easing.InOutCubic
        onFinished: ring.settled = ring.position
    }

    implicitWidth: side
    implicitHeight: side
    padding: 0
    indeterminate: false
    font.pixelSize: Math.max(11, Math.round(side * 0.2))
    font.weight: Font.Medium

    Accessible.name: label

    background: Item {}

    contentItem: Item {
        id: face
        implicitWidth: ring.side
        implicitHeight: ring.side
        readonly property real r: (Math.min(width, height) - ring.thickness) / 2
        readonly property real low: ring.easing ? ring.shown : Math.min(ring.settled, ring.position)
        readonly property real high: Math.max(ring.settled, ring.position)
        // Clockwise from the top, or anticlockwise when mirrored.
        readonly property real turn: ring.mirrored ? -360 : 360

        Shape {
            anchors.fill: parent
            // The track.
            ShapePath {
                strokeColor: ring.track
                strokeWidth: ring.thickness
                fillColor: rgba(0, 0, 0, 0)
                PathAngleArc {
                    centerX: face.width / 2
                    centerY: face.height / 2
                    radiusX: face.r
                    radiusY: face.r
                    startAngle: -90
                    sweepAngle: 360
                }
            }
            // What stays from one value to the next.
            ShapePath {
                strokeColor: face.low > 0 ? ring.mark : rgba(0, 0, 0, 0)
                strokeWidth: ring.thickness
                fillColor: rgba(0, 0, 0, 0)
                capStyle: ShapePath.RoundCap
                PathAngleArc {
                    centerX: face.width / 2
                    centerY: face.height / 2
                    radiusX: face.r
                    radiusY: face.r
                    startAngle: -90
                    sweepAngle: face.turn * face.low
                }
            }
        }
        // With reduced motion, the part that changes: fading in where the
        // ring grows, out where it shrinks.
        Shape {
            id: changing
            anchors.fill: parent
            visible: !ring.easing && face.high > face.low
            ShapePath {
                strokeColor: ring.mark
                strokeWidth: ring.thickness
                fillColor: rgba(0, 0, 0, 0)
                capStyle: ShapePath.RoundCap
                PathAngleArc {
                    centerX: face.width / 2
                    centerY: face.height / 2
                    radiusX: face.r
                    radiusY: face.r
                    startAngle: -90 + face.turn * face.low
                    sweepAngle: face.turn * (face.high - face.low)
                }
            }
        }
        Text {
            visible: ring.showsValue
            anchors.centerIn: parent
            text: ring.valueText
            color: ring.valueInk
            font.family: ring.font.family
            font.pixelSize: ring.font.pixelSize
            font.weight: ring.font.weight
            font.italic: ring.font.italic
            Accessible.ignored: true
        }
    }
}
