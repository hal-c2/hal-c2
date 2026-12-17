// Two versions of one thing laid over each other, as daisyUI's diff: a
// line splits them, with `before` on its start side and `after` on its end,
// and dragging it, or the arrow keys a hundredth at a time, shows more of
// one or the other. Built on Slider, so a screen reader reads a slider
// named by `label` at how much of `before` shows, 0 to 100.
//
//     Diff {
//         label: t`Photo, before and after the edit`
//         before: Image { anchors.fill: parent; source: url("raw.jpg") }
//         after: Image { anchors.fill: parent; source: url("edited.jpg") }
//     }
//
//     Diff { grip: "#101820"; gripInk: "#ffffff"; edge: "#101820" }
//
// What the look gives (`grip`, `gripInk`, `edge`) a using file sets.
//
// The line follows the pointer as it is: nothing eases, so there is
// nothing for reduced motion to take out.
import Ljos.Ui
import Ljos.Core
import Ljos.Controls

Slider {
    id: diff

    // What a screen reader calls it.
    property string label: ""
    // What shows on the start side of the line, and what on the end.
    property alias before: beforeSlot.data
    property alias after: afterSlot.data

    // Where the line is, from the left edge: the middle of the handle,
    // which is the line alone (the grip overhangs it), so that the line
    // stays under the pointer that drags it.
    readonly property real line: 2
    readonly property real split: line / 2 + visualPosition * (width - line)
    // The line and the round grip on it: the base, so it stands out on
    // either picture, with the base's content for the grip's mark.
    property color grip: Look.base100
    property color gripInk: Look.baseContent
    // The ring round the grip.
    property color edge: Look.base300

    from: 0
    to: 100
    value: 50
    stepSize: 1
    padding: 0
    implicitWidth: 480
    implicitHeight: 270

    Accessible.name: label

    background: Item {
        clip: true

        Item {
            id: afterSlot
            width: diff.width
            height: diff.height
        }
        // The start side, cut at the line: the left of it, or with the
        // layout mirrored the right.
        Item {
            id: beforeCut
            x: diff.mirrored ? diff.split : 0
            width: diff.mirrored ? diff.width - diff.split : diff.split
            height: diff.height
            clip: true
            Item {
                id: beforeSlot
                x: -beforeCut.x
                width: diff.width
                height: diff.height
            }
        }
    }

    handle: Item {
        x: diff.split - width / 2
        width: diff.line
        height: diff.height

        Rectangle {
            anchors.fill: parent
            fill: diff.grip
        }
        Rectangle {
            id: knob
            x: (parent.width - width) / 2
            y: (parent.height - height) / 2
            width: 32
            height: 32
            radius: width / 2
            fill: diff.grip
            border.width: Look.border
            border.color: diff.edge
            Glyph {
                anchors.centerIn: parent
                name: "grip-vertical"
                size: 16
                color: diff.gripInk
            }
            // The keyboard's place, around the grip.
            Rectangle {
                anchors.fill: parent
                anchors.margins: -3
                radius: width / 2
                fill: rgba(0, 0, 0, 0)
                border.width: 2
                border.color: Look.focusRing
                visible: diff.visualFocus
            }
        }
    }
}
