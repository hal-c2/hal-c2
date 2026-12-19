// A value along a track, as daisyUI's range and shadcn's slider: the
// track filled in a colour up to a round thumb. Built on Slider, so a drag
// or a click moves it, the arrow keys, Page Up and Down, Home and End step
// it, and a screen reader reads a slider with its value and range, named
// by `label`. While it is held or has the keyboard a halo grows around the
// thumb; with reduced motion the halo only fades in, at its full size.
//
//     Slider { label: t`Volume`; from: 0; to: 100; value: 40 }
//     Slider { label: t`Brightness`; color: "primary"; size: "sm"; stepSize: 0.1 }
//     Slider { label: t`Warmth`; ink: "#c2410c"; thumb: "#fff7ed"; thickness: 10; knob: 24 }
//
// Its fill and thumb edge (`ink`), `track`, `thumb`, `radius`, `thickness`
// and `knob` a using file sets; `background` and `handle` are parts.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls
import "look.ts" as L

Slider {
    id: slider

    // What a screen reader calls it.
    property string label: ""
    // Read with its name by a screen reader.
    property string hint: ""
    property L.Color color: "base"
    property L.Size size: "md"

    // A line on the base: 3:1 against it in every theme.
    property color ink: color === "base" ? Look.baseContent : Look.ink(color, 3)
    readonly property color mark: ink
    property color track: Look.mix(Look.base100, ink, 0.2)
    property color thumb: Look.base100
    // The track's height, its corners, and the thumb's side.
    property real thickness: [4, 4, 6, 8, 10][L.sizes.indexOf(size)] ?? 6
    property real radius: thickness / 2
    property real knob: L.selectorSize(size) - 4
    // How the halo shows: it grows in, or with reduced motion only fades.
    readonly property bool lit: pressed || visualFocus || hovered
    readonly property real haloScale: halo.scale
    readonly property real haloOpacity: halo.opacity

    hoverEnabled: true
    padding: Math.ceil(knob / 2) + 4
    implicitWidth: 200
    implicitHeight: L.fieldHeight(size)
    opacity: enabled ? 1 : 0.5

    Accessible.role: Accessible.Slider
    Accessible.name: label
    Accessible.description: hint

    background: Rectangle {
        id: track
        x: slider.leftPadding + (slider.horizontal ? 0 : (slider.availableWidth - width) / 2)
        y: slider.topPadding + (slider.horizontal ? (slider.availableHeight - height) / 2 : 0)
        width: slider.horizontal ? slider.availableWidth : slider.thickness
        height: slider.horizontal ? slider.thickness : slider.availableHeight
        radius: slider.radius
        fill: slider.track

        // Filled from the start (the bottom, standing up) to the value.
        Rectangle {
            objectName: "filled"
            x: slider.horizontal ? (slider.mirrored ? track.width - width : 0) : 0
            y: slider.horizontal ? 0 : track.height - height
            width: slider.horizontal ? slider.position * track.width : track.width
            height: slider.horizontal ? track.height : slider.position * track.height
            radius: track.radius
            fill: slider.mark
        }
    }

    handle: Item {
        x: slider.leftPadding + (slider.horizontal
            ? slider.visualPosition * slider.availableWidth - width / 2
            : (slider.availableWidth - width) / 2)
        y: slider.topPadding + (slider.horizontal
            ? (slider.availableHeight - height) / 2
            : slider.visualPosition * slider.availableHeight - height / 2)
        width: slider.knob
        height: slider.knob

        Rectangle {
            id: halo
            anchors.centerIn: parent
            width: parent.width + 12
            height: width
            radius: width / 2
            fill: Look.mix(Look.base100, slider.mark, 0.2)
            opacity: slider.lit ? 1 : 0
            scale: slider.lit || Motion.reduced ? 1 : 0.5
            Behavior on opacity { NumberAnimation { duration: Motion.enterSmallFrequent; easing.type: Easing.OutCubic } }
            Behavior on scale {
                enabled: !Motion.reduced
                NumberAnimation { duration: Motion.enterSmall; easing.type: Easing.OutCubic }
            }
        }
        Rectangle {
            anchors.fill: parent
            radius: width / 2
            fill: slider.thumb
            border.width: 2
            border.color: slider.mark
        }
        // The keyboard's place.
        Rectangle {
            anchors.fill: parent
            anchors.margins: -4
            radius: width / 2
            fill: rgba(0, 0, 0, 0)
            border.width: 2
            border.color: Look.focusRing
            visible: slider.visualFocus
        }
    }
}
