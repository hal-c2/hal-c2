// A desktop window drawn around what is put in it, to show a screen of
// an app on a page: a bar with three dots and a title over its content.
// daisyUI's mockup-window.
//
// What it holds is live: it takes clicks and the focus as anywhere else.
// It is clipped square, inset from the rounded corners so they stay round.
//
//     MockupWindow {
//         label: t`Settings`
//         width: 480; height: 300
//         Text { anchors.centerIn: parent; text: t`Hello!` }
//     }
//     MockupWindow { label: t`Settings`; titled: true; ground: "#fff8e6"; ink: "#112233"; padding: 0 }
//
// What the look gives (`ground`, `ink`, `line`, `dots`, `radius`,
// `padding`, `font`) a using file sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Layout

Rectangle {
    id: frame

    // What a screen reader calls it, and the title on its bar.
    property string label: ""
    property bool titled: false
    default property alias content: body.data
    // Drawn on the base's ground with a line around it, or on a faint grey.
    property bool bordered: true

    // Its ground, the title, its border and the line under the bar, and
    // the three dots: the look's until set.
    property color ground: bordered ? Look.base100 : Look.mix(Look.base200, Look.baseContent, 0.08)
    property color ink: Look.muted
    property color line: Look.base300
    property color dots: Look.mix(Look.base300, Look.baseContent, 0.25)
    // How far what it holds is set in from its sides and its foot; the
    // default keeps it inside the rounded corners.
    property real padding: Math.ceil(radius * 0.3)
    // The title's type.
    property font font
    font.pixelSize: 12

    readonly property real bar: 36
    readonly property real inset: padding
    // Where what it holds is drawn, below the bar.
    readonly property real bodyWidth: body.width
    readonly property real bodyHeight: body.height

    implicitWidth: 480
    implicitHeight: 300
    radius: Look.radiusBox
    fill: ground
    border.width: bordered ? Math.max(Look.border, 1) : 0
    border.color: line

    Accessible.role: Accessible.Grouping
    Accessible.name: label

    WindowDots {
        objectName: frame.objectName.length > 0 ? frame.objectName + "-dots" : ""
        color: frame.dots
        x: 16
        y: (frame.bar - height) / 2
    }
    Text {
        objectName: frame.objectName.length > 0 ? frame.objectName + "-title" : ""
        visible: frame.titled && frame.label.length > 0
        x: 72
        width: frame.width - 144
        y: (frame.bar - height) / 2
        text: frame.label
        align: Text.AlignHCenter
        elide: Text.ElideRight
        color: frame.ink
        font.family: frame.font.family
        font.pixelSize: frame.font.pixelSize
        font.weight: frame.font.weight
        font.italic: frame.font.italic
        Accessible.ignored: true
    }
    Rectangle {
        objectName: frame.objectName.length > 0 ? frame.objectName + "-rule" : ""
        visible: frame.bordered
        y: frame.bar
        width: frame.width
        height: Math.max(Look.border, 1)
        fill: frame.line
    }

    Item {
        id: body
        objectName: frame.objectName.length > 0 ? frame.objectName + "-body" : ""
        x: frame.inset
        y: frame.bar + Math.max(Look.border, 1)
        width: frame.width - 2 * frame.inset
        height: frame.height - y - frame.inset
        clip: true
    }
}
