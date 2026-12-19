// A row of choices that narrows to the one picked, as daisyUI's filter:
// pick one and the others go, and a button to bring them back takes the
// row's start. The choices are Toggles read as radio buttons in a group
// named by `label`; a click on the one picked, or the reset button, shows
// them all again. The others shrink a little and fade as they go; with
// reduced motion they only fade. The row closes up once they are out of
// sight (Ljos.Layout's Row has no move transition to slide it).
//
//     Filter { label: t`Platform`; model: [t`Linux`, t`macOS`, t`Windows`]; onActivated: (i: int) => show(i) }
//     Filter { label: t`Size`; model: [t`S`, t`M`, t`L`]; variant: "soft"; spacing: 2; reset.radius: 999 }
//
// A using file sets the choices' variant and the gap (`variant`,
// `spacing`), a knob of the reset button (`reset`), and replaces a
// choice whole (`delegate`).
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Layout
import "look.ts" as L

Row {
    id: filter

    property string label: ""
    property list<string> model: []
    property list<string> icons: []
    // The choice picked, or -1 for all of them.
    property int currentIndex: -1
    property L.Color color: "primary"
    property L.Size size: "md"
    // How a choice is drawn (one of Toggle's variants).
    property string variant: "outline"
    // The reset button, to set a knob of it (`reset.radius`).
    readonly property alias reset: resetButton
    // A choice, replaced whole; it is given `modelData` (its text) and
    // `index`, is checked while `index === currentIndex`, and calls
    // `pick(index)`, or `pick(-1)` to show them all.
    property Component delegate: Component {
        Toggle {
            required property string modelData
            required property int index
            // Kept while nothing is picked, or while it is.
            readonly property bool kept: filter.currentIndex < 0 || filter.currentIndex === index
            objectName: filter.objectName.length > 0 ? `${filter.objectName}-${index}` : ""
            text: modelData
            iconName: filter.icons[index] ?? ""
            color: filter.color
            variant: filter.variant
            size: filter.size
            choice: true
            checked: index === filter.currentIndex
            // How far it has gone: scale and opacity, as it leaves.
            readonly property real going: 1 - opacity
            opacity: kept ? 1 : 0
            scale: kept || Motion.reduced ? 1 : 0.85
            visible: kept || opacity > 0
            Behavior on opacity { NumberAnimation { duration: Motion.moveSmall; easing.type: Easing.OutCubic } }
            Behavior on scale {
                enabled: !Motion.reduced
                NumberAnimation { duration: Motion.moveSmall; easing.type: Easing.OutCubic }
            }
            onToggled: filter.pick(checked ? index : -1)
        }
    }
    // What the reset button says to a screen reader.
    property string resetText: t`Show all`
    // A choice was picked, or (-1) all were shown again.
    signal activated(index: int)

    spacing: 6
    Accessible.role: Accessible.Grouping
    Accessible.name: label

    function pick(index: int): void {
        filter.currentIndex = index
        filter.activated(index)
    }

    Button {
        id: resetButton
        objectName: filter.objectName.length > 0 ? `${filter.objectName}-reset` : ""
        readonly property bool wanted: filter.currentIndex >= 0
        text: filter.resetText
        iconName: "x"
        square: true
        variant: "outline"
        size: filter.size
        opacity: wanted ? 1 : 0
        scale: wanted || Motion.reduced ? 1 : 0.85
        visible: wanted || opacity > 0
        Behavior on opacity { NumberAnimation { duration: Motion.moveSmall; easing.type: Easing.OutCubic } }
        Behavior on scale {
            enabled: !Motion.reduced
            NumberAnimation { duration: Motion.moveSmall; easing.type: Easing.OutCubic }
        }
        onClicked: filter.pick(-1)
    }

    Repeater {
        model: filter.model
        delegate: filter.delegate
    }
}
