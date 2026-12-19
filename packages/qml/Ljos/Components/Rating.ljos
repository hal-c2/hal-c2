// A row of stars the user picks a number of, as daisyUI's rating. Built on
// Slider, so the arrow keys, Home and End and a screen reader move it, and
// a screen reader reads a slider named by `label` at its value out of
// `count`; a click on a star picks that many. A star being lit pops up to
// its size as it fills; with reduced motion it only fades in. Zero is no
// rating: the keys reach it, and a click on the star already picked clears
// it where `clearable`.
//
//     Rating { label: t`Your rating`; value: 3 }
//     Rating { label: t`Mood`; icon: "heart"; color: "error"; count: 5; clearable: true }
//     Rating { label: t`Taste`; lit: "#e8590c"; unlit: "#f1e3d3"; spacing: 6 }
//
// The lit and unlit colours (`lit`, `unlit`) and the gap (`spacing`) a
// using file sets, and a star is replaced whole (`delegate`).
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls as C
import Ljos.Layout
import "look.ts" as L

C.Slider {
    id: rating

    property string label: ""
    property string hint: ""
    property int count: 5
    // The mark each star is drawn with.
    property string icon: "star"
    property L.Color color: "warning"
    property L.Size size: "md"
    // A click on the star already picked clears the rating.
    property bool clearable: false
    // Shows a rating that cannot be changed.
    property bool readOnly: false
    // Off: dimmed and out of reach, as `enabled: false` is elsewhere.
    property bool interactive: true
    // The stars a pointer resting on one would pick, or -1.
    property int previewing: -1
    signal rated(stars: int)

    // A lit star and an unlit one: the look's until set.
    property color lit: color === "base" ? Look.baseContent : Look.ink(color, 3)
    property color unlit: Look.mix(Look.base100, Look.baseContent, 0.2)
    // The gap between the stars.
    spacing: 2
    // How many stars are lit now: the value, or what a pointer resting on
    // a star would pick.
    readonly property int litCount: previewing >= 0 ? previewing : Math.round(value)
    // A star, replaced whole; it is given its place as `modelData` (from
    // 0) and is lit while `modelData < litCount`. Picking stays the
    // rating's.
    property Component delegate: Component {
        Item {
            id: drawn
            required property int modelData
            readonly property bool on: modelData < rating.litCount
            // How far the lit star has popped up and shown.
            readonly property real pop: litStar.scale
            readonly property real shown: litStar.opacity
            objectName: rating.objectName.length > 0 ? `${rating.objectName}-${modelData}` : ""
            anchors.fill: parent

            Glyph {
                anchors.centerIn: parent
                name: rating.icon
                size: rating.star - 4
                color: rating.unlit
                filled: true
                strokeWidth: 1
            }
            Glyph {
                id: litStar
                anchors.centerIn: parent
                name: rating.icon
                size: rating.star - 4
                color: rating.lit
                filled: true
                strokeWidth: 1
                opacity: drawn.on ? 1 : 0
                scale: drawn.on || Motion.reduced ? 1 : 0.6
                Behavior on opacity { NumberAnimation { duration: Motion.enterSmallFrequent; easing.type: Easing.OutCubic } }
                Behavior on scale {
                    enabled: !Motion.reduced
                    NumberAnimation { duration: Motion.enterSmall; easing.type: Easing.OutCubic }
                }
            }
        }
    }
    readonly property real star: L.iconSize(size) + 8

    from: 0
    to: count
    stepSize: 1
    snapMode: C.Slider.SnapAlways
    // Read only: it takes no input, yet shows at full strength, as a
    // disabled control would not.
    enabled: !readOnly && interactive
    opacity: enabled || readOnly ? 1 : 0.5
    padding: 0
    implicitWidth: row.implicitWidth
    implicitHeight: star + 4
    onMoved: rating.rated(Math.round(value))

    Accessible.name: label
    Accessible.description: [hint, t`${Math.round(value)} of ${count}`].filter((s: string) => s.length > 0).join(". ")

    handle: Item {}
    background: Item {
        implicitWidth: row.implicitWidth
        implicitHeight: row.implicitHeight
        Row {
            id: row
            anchors.verticalCenter: parent.verticalCenter
            spacing: rating.spacing
            Repeater {
                model: rating.count
                Item {
                    id: slot
                    required property int index
                    width: rating.star
                    height: rating.star

                    // The star drawn, given its place.
                    Repeater {
                        model: [slot.index]
                        delegate: rating.delegate
                    }
                    Hover {
                        enabled: !rating.readOnly
                        cursorShape: Cursor.PointingHand
                        onHoveredChanged: {
                            if (hovered) rating.previewing = slot.index + 1
                            else if (rating.previewing === slot.index + 1) rating.previewing = -1
                        }
                    }
                    Tap {
                        enabled: !rating.readOnly
                        onTapped: {
                            const picked = rating.clearable && Math.round(rating.value) === slot.index + 1 ? 0 : slot.index + 1
                            rating.value = picked
                            rating.forceActiveFocus()
                            rating.rated(picked)
                        }
                    }
                }
            }
        }
        // The keyboard's place, around the row.
        Rectangle {
            anchors.fill: row
            anchors.margins: -3
            radius: Look.radiusField
            fill: rgba(0, 0, 0, 0)
            border.width: 2
            border.color: Look.focusRing
            visible: rating.visualFocus
        }
    }
}
