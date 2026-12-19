// How far something is, as daisyUI's progress: a rounded track filled from
// the start in a colour. Built on ProgressBar, so a screen reader reads a
// progress indicator with its value and range. The fill eases to a new
// value; with reduced motion it does not grow or shrink, the part that
// changes fades in or out where it is. Not knowing how far, a short fill
// sweeps along the track; with reduced motion it stays and pulses.
//
//     Progress { value: 0.4; label: t`Uploading` }
//     Progress { indeterminate: true; color: "primary" }
//     Progress { value: 0.6; ink: "#0e7c66"; track: "#d7efe9"; radius: 2 }
//
// Its fill (`ink`), `track`, `radius` and `thickness` a using file sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls
import "look.ts" as L

ProgressBar {
    id: bar

    // What a screen reader calls it.
    property string label: ""
    property L.Color color: "base"
    property real thickness: 8

    // A line on the base: 3:1 against it in every theme.
    property color ink: color === "base" ? Look.baseContent : Look.ink(color, 3)
    readonly property color mark: ink
    // The track under the fill.
    property color track: Look.mix(Look.base100, ink, 0.2)
    // The track's and the fill's corners: round until set.
    property real radius: thickness / 2
    // How it shows a change of value: it eases, or with reduced motion the
    // part that changes fades. `shown` is the length the fill has now, 0 to
    // 1 of the track; `fade` how far the change has faded, 0 to 1.
    // (The fade is the opacity of the part that changes: reduced motion
    // keeps an animation of opacity, but not one of a number of our own.)
    readonly property bool easing: !Motion.reduced
    readonly property real shown: easing ? eased : position
    readonly property bool grows: position > settled
    readonly property real fade: position === settled ? 1 : grows ? changing.opacity : 1 - changing.opacity
    // Not knowing how far: the sweep moves, or with reduced motion pulses.
    readonly property bool sweeping: indeterminate && visible && !Motion.reduced
    readonly property bool pulsing: indeterminate && visible && Motion.reduced
    readonly property real sweep: band.phase

    // The fill's length as it eases to the value.
    property real eased: position
    Behavior on eased {
        enabled: bar.easing
        NumberAnimation { duration: Motion.moveSmall; easing.type: Easing.OutCubic }
    }
    // With reduced motion, the value shown before this change: the part
    // between it and the new one fades.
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
        from: bar.grows ? 0 : 1
        to: bar.grows ? 1 : 0
        duration: Motion.moveSmall
        easing.type: Easing.InOutCubic
        onFinished: bar.settled = bar.position
    }

    implicitWidth: 200
    implicitHeight: thickness
    padding: 0

    Accessible.name: label

    background: Rectangle {
        implicitWidth: 200
        implicitHeight: bar.thickness
        radius: bar.radius
        fill: bar.track
    }

    contentItem: Item {
        id: track
        implicitWidth: 200
        implicitHeight: bar.thickness

        Item {
            id: content
            anchors.fill: parent
            visible: false
            layer.enabled: true

            // What stays from one value to the next.
            Rectangle {
                objectName: "fill"
                visible: !bar.indeterminate
                readonly property real length: bar.easing ? bar.shown : Math.min(bar.settled, bar.position)
                x: bar.mirrored ? track.width - width : 0
                width: length * track.width
                height: track.height
                // Round at its end too, as the track.
                radius: bar.radius
                fill: bar.mark
            }
            // With reduced motion, the part that changes: fading in where
            // the fill grows, out where it shrinks.
            Rectangle {
                id: changing
                readonly property real low: Math.min(bar.settled, bar.position)
                readonly property real high: Math.max(bar.settled, bar.position)
                visible: !bar.indeterminate && !bar.easing
                x: bar.mirrored ? track.width - high * track.width : low * track.width
                width: (high - low) * track.width
                height: track.height
                fill: bar.mark
            }
            Rectangle {
                id: band
                property real phase: 0
                readonly property real along: -width + (track.width + width) * phase
                visible: bar.indeterminate
                width: track.width * (Motion.reduced ? 1 / 3 : 1 / 4)
                height: track.height
                x: bar.mirrored ? track.width - width - along : (bar.sweeping ? along : 0)
                radius: bar.radius
                fill: bar.mark
                NumberAnimation on phase {
                    running: bar.sweeping
                    from: 0
                    to: 1
                    duration: Motion.loopPanel
                    easing.type: Easing.InOutSine
                    loops: Animation.Infinite
                }
                SequentialAnimation on opacity {
                    running: bar.pulsing
                    loops: Animation.Infinite
                    NumberAnimation { to: 0.35; duration: 800; easing.type: Easing.InOutSine }
                    NumberAnimation { to: 1; duration: 800; easing.type: Easing.InOutSine }
                }
            }
        }
        Rectangle {
            id: cut
            anchors.fill: parent
            radius: bar.radius
            fill: rgba(0, 0, 0, 1)
            layer.enabled: true
            visible: false
        }
        MultiEffect {
            anchors.fill: parent
            source: content
            maskSource: cut
            maskEnabled: true
        }
    }
}
