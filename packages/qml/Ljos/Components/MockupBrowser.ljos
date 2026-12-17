// A browser window drawn around what is put in it, to show a web page on
// a page: three dots and an address over its content. daisyUI's
// mockup-browser.
//
// What it holds is live: it takes clicks and the focus as anywhere else.
//
//     MockupBrowser {
//         address: "https://ljos.dev"
//         width: 480; height: 300
//         Text { anchors.centerIn: parent; text: t`Hello!` }
//     }
//     MockupBrowser { address: "https://ljos.dev"; ground: "#fff8e6"; radius: 4; padding: 0 }
//
// What the look gives (`ground`, `ink`, `line`, `field`, `dots`, `radius`,
// `padding`, `font`) a using file sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Layout

Rectangle {
    id: frame

    // What a screen reader calls it; the address by default.
    property string label: address
    // The address shown in its bar.
    property string address: ""
    default property alias content: body.data
    property bool bordered: true

    // Its ground, the address's text, its border and the line under the
    // bar, the address's pill and the three dots: the look's until set.
    property color ground: bordered ? Look.base100 : Look.mix(Look.base200, Look.baseContent, 0.08)
    property color ink: Look.muted
    property color line: Look.base300
    property color field: bordered ? Look.base200 : Look.base100
    property color dots: Look.mix(Look.base300, Look.baseContent, 0.25)
    // How far what it holds is set in from its sides and its foot; the
    // default keeps it inside the rounded corners.
    property real padding: Math.ceil(radius * 0.3)
    // The address's type.
    property font font
    font.pixelSize: 12

    readonly property real bar: 48
    readonly property real inset: padding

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
    Rectangle {
        id: pill
        objectName: frame.objectName.length > 0 ? frame.objectName + "-address" : ""
        x: 72
        y: (frame.bar - height) / 2
        width: Math.max(0, Math.min(frame.width - 144, 480))
        height: 28
        radius: Look.radiusField
        fill: frame.field
        visible: frame.address.length > 0 && width > 40
        Accessible.role: Accessible.StaticText
        Accessible.name: frame.address

        Text {
            x: 12
            width: pill.width - 24
            y: (pill.height - height) / 2
            text: frame.address
            elide: Text.ElideRight
            color: frame.ink
            font.family: frame.font.family
            font.pixelSize: frame.font.pixelSize
            font.weight: frame.font.weight
            font.italic: frame.font.italic
            Accessible.ignored: true
        }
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
