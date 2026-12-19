// A bar of a ScrollArea: a rounded thumb on a clear track, as shadcn's
// scroll area draws it. The ScrollArea it is in sets when it shows.
//
// It fades in as it shows and out a while after, never at once: the
// notches of a wheel would make it flicker. A fade moves nothing, so
// reduced motion keeps it.
//
// The colour its thumb is a tint of (`ink`), its track (`ground`), how
// thick it is and its thumb's corners (`thickness`, `radius`) a using
// file sets, or the ScrollArea it is in.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls as C

C.ScrollBar {
    id: bar

    // When it shows: "hover" while the pointer is over its area or it is
    // scrolled, "scroll" only while it is scrolled, "always".
    property string showing: "hover"
    // Whether the pointer is over the ScrollArea it is in.
    property bool areaHovered: false

    readonly property bool wanted: size < 1
        && (showing === "always" || active || hovered || pressed
            || (showing === "hover" && areaHovered))
    // How opaque the thumb is drawn now.
    readonly property real thumbOpacity: thumb.opacity
    // What the thumb is a tint of (at rest a light one that still reads
    // on the grounds, under the pointer a deeper one), and the track: the
    // look's until set.
    property color ink: Look.baseContent
    property color ground: rgba(0, 0, 0, 0)
    // How thick the bar is, and the thumb's corners.
    property real thickness: 10
    property real radius: Math.min(thumb.width, thumb.height) / 2
    readonly property color thumbFill: pressed || hovered
        ? Look.mix(Look.base100, ink, 0.55)
        : Look.reach(Look.mix(Look.base100, ink, 0.3), ink, [Look.base100, Look.base200], 3)

    padding: 2
    hoverEnabled: true
    implicitWidth: thickness
    implicitHeight: thickness
    minimumSize: vertical ? 20 / Math.max(1, height) : 20 / Math.max(1, width)

    Accessible.role: Accessible.ScrollBar

    onWantedChanged: {
        if (wanted) {
            hide.stop()
            show.restart()
        } else {
            show.stop()
            hide.restart()
        }
    }
    Component.onCompleted: if (wanted) thumb.opacity = 1

    NumberAnimation {
        id: show
        target: thumb
        property: "opacity"
        to: 1
        duration: Motion.enterSmallFrequent
        easing.type: Easing.OutCubic
    }
    SequentialAnimation {
        id: hide
        PauseAnimation { duration: 600 }
        NumberAnimation {
            target: thumb
            property: "opacity"
            to: 0
            duration: Motion.exitSmall
            easing.type: Easing.OutCubic
        }
    }

    background: Rectangle { fill: bar.ground }
    contentItem: Rectangle {
        id: thumb
        radius: bar.radius
        fill: bar.thumbFill
        opacity: 0
        Behavior on fill { ColorAnimation { duration: Motion.enterSmallFrequent } }
    }
}
