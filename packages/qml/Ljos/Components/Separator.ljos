// A line between groups of things, across or down, as shadcn's separator
// and daisyUI's divider: plain, in a colour, or with a word in its middle
// ("or"). By itself it is only drawn, as shadcn's is; `decorative: false`
// makes a screen reader read it as a separator (and its text as its name).
//
//     Separator { width: parent.width }
//     Separator { width: parent.width; text: t`or`; color: "primary" }
//     Separator { vertical: true; height: 24 }
//     Separator { width: parent.width; text: t`or`; line: "#c8102e"; thickness: 2 }
//
// Its `line`, `thickness`, the word's `ink` and `font` a using file sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Layout
import "look.ts" as L

Item {
    id: separator

    // Down rather than across.
    property bool vertical: false
    // A word in the line's middle.
    property string text: ""
    property L.Color color: "base"
    property L.Size size: "md"
    // Only drawn; false reads it to a screen reader as a separator.
    property bool decorative: true

    // A plain line is faint, as daisyUI's; a coloured one is a line's 3:1
    // on the base.
    property color line: color === "base" ? Look.mix(Look.base100, Look.baseContent, 0.15) : Look.ink(color, 3)
    property real thickness: Math.max(Look.border, 1)
    // The word's colour and type.
    property color ink: Look.muted
    property font font
    font.pixelSize: L.fontSize(size) - 1
    readonly property bool worded: text.length > 0
    readonly property real gap: worded ? L.padding(size) / 2 : 0

    implicitWidth: vertical ? Math.max(thickness, worded ? label.implicitWidth : 0) : 200
    implicitHeight: vertical ? 120 : Math.max(thickness, worded ? label.implicitHeight : 0)

    Accessible.role: Accessible.Separator
    Accessible.name: text
    Accessible.ignored: decorative

    // Before the word (or the whole line), then after it.
    Rectangle {
        objectName: "line-0"
        x: separator.vertical ? (separator.width - width) / 2 : 0
        y: separator.vertical ? 0 : (separator.height - height) / 2
        width: separator.vertical ? separator.thickness
            : separator.worded ? Math.max(0, (separator.width - label.implicitWidth) / 2 - separator.gap) : separator.width
        height: separator.vertical
            ? (separator.worded ? Math.max(0, (separator.height - label.implicitHeight) / 2 - separator.gap) : separator.height)
            : separator.thickness
        fill: separator.line
    }
    Text {
        id: label
        visible: separator.worded
        anchors.centerIn: parent
        text: separator.text
        color: separator.ink
        font.family: separator.font.family
        font.pixelSize: separator.font.pixelSize
        font.weight: separator.font.weight
        font.italic: separator.font.italic
        Accessible.ignored: true
    }
    Rectangle {
        objectName: "line-1"
        visible: separator.worded
        x: separator.vertical ? (separator.width - width) / 2 : separator.width - width
        y: separator.vertical ? separator.height - height : (separator.height - height) / 2
        width: separator.vertical ? separator.thickness : Math.max(0, (separator.width - label.implicitWidth) / 2 - separator.gap)
        height: separator.vertical ? Math.max(0, (separator.height - label.implicitHeight) / 2 - separator.gap) : separator.thickness
        fill: separator.line
    }
}
