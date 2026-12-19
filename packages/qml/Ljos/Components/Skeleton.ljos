// A shape that stands where something is still loading, as daisyUI's
// skeleton: a tint of the page with a light that sweeps across it. With
// reduced motion nothing sweeps; it is a still tint. A screen reader does
// not read it: the place that loads says it is busy, not each of its
// stand-ins.
//
//     Skeleton { width: 200; height: 16 }
//     Skeleton { width: 48; height: 48; circle: true }
//     Skeleton { width: 200; height: 12; ground: "#e7e2d8"; radius: 2 }
import Ljos.Ui
import Ljos.Core
import Ljos.Design

Item {
    id: skeleton

    // Round, as a stand-in for an avatar; else a box with the look's
    // corners.
    property bool circle: false
    property real radius: circle ? Math.min(width, height) / 2 : Look.radiusBox
    property bool running: visible

    // How it shows it is loading: the light sweeps, or with reduced motion
    // it is a still tint. `sweep` is where the light is, from 0 (before the
    // start) to 1 (past the end).
    readonly property bool shimmering: running && !Motion.reduced
    readonly property bool still: !shimmering
    readonly property real sweep: light.sweep
    // daisyUI's skeleton is base-300. Ljós's own look has no such step: its
    // base-300 is the line colour, too heavy for a stand-in, so take a
    // third of the way to it from the surface.
    // Set, it is the ground; the light that sweeps is a mix of it and the
    // page.
    property color ground: Look.named ? Look.base300 : Look.mix(Look.base200, Look.base300, 0.35)
    readonly property color tint: ground

    implicitWidth: 120
    implicitHeight: 16

    Accessible.ignored: true

    Item {
        id: content
        anchors.fill: parent
        visible: false
        layer.enabled: true

        Rectangle {
            anchors.fill: parent
            fill: skeleton.tint
        }
        Rectangle {
            id: light
            property real sweep: 0
            visible: skeleton.shimmering
            width: Math.max(skeleton.width, skeleton.height) * 0.75
            height: parent.height
            x: -width + (parent.width + width) * sweep
            gradient: Gradient {
                orientation: Gradient.Horizontal
                GradientStop { position: 0; color: Look.mix(skeleton.tint, Look.base100, 0) }
                GradientStop { position: 0.5; color: Look.mix(skeleton.tint, Look.base100, 0.6) }
                GradientStop { position: 1; color: Look.mix(skeleton.tint, Look.base100, 0) }
            }
            NumberAnimation on sweep {
                running: skeleton.shimmering
                from: 0
                to: 1
                duration: Motion.loopScreen
                easing.type: Easing.InOutSine
                loops: Animation.Infinite
            }
        }
    }
    Rectangle {
        id: cut
        anchors.fill: parent
        radius: skeleton.radius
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
