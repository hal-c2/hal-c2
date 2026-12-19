// A key of the keyboard, as daisyUI's and shadcn's kbd: its name in a
// small raised cap, at one of five sizes. A row of them with "+" between
// is a chord (`keys`). A screen reader reads the keys as text.
//
//     Kbd { text: "Esc" }
//     Kbd { keys: ["Ctrl", "K"]; size: "sm" }
//     Kbd { text: "Esc"; ground: "#1d232a"; ink: "#ffffff"; radius: 2 }
//
// Each cap's `ground`, `ink`, `line` (its edge and its thicker foot),
// `radius` and `font` a using file sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Layout
import "look.ts" as L

Row {
    id: kbd

    // One key's name, or several pressed together.
    property string text: ""
    property list<string> keys: []
    property L.Size size: "md"

    readonly property list<string> shown: keys.length > 0 ? keys : [text]
    readonly property real cap: L.badgeHeight(size)
    property color ground: Look.base200
    property color ink: Look.baseContent
    property color line: Look.mix(Look.base300, Look.baseContent, 0.2)
    property real radius: Look.radiusSelector
    property font font
    font.family: "monospace"
    font.pixelSize: L.fontSize(size) - 1
    font.weight: Font.Medium

    spacing: 4
    Accessible.role: Accessible.StaticText
    Accessible.name: shown.join("+")

    Repeater {
        model: kbd.shown
        Row {
            required property string modelData
            required property int index
            spacing: 4
            Text {
                visible: index > 0
                text: "+"
                color: Look.muted
                font.size: L.fontSize(kbd.size) - 1
                Layout.alignment: Align.VCenter
                Accessible.ignored: true
            }
            // The cap: its lower edge thicker, so it stands on the page.
            Rectangle {
                id: cap
                objectName: kbd.objectName.length > 0 ? `${kbd.objectName}-${index}` : ""
                implicitHeight: kbd.cap
                implicitWidth: Math.max(kbd.cap, name.implicitWidth + kbd.cap * 0.6)
                radius: kbd.radius
                fill: kbd.ground
                border.width: Math.max(Look.border, 1)
                border.color: kbd.line
                Layout.alignment: Align.VCenter
                Rectangle {
                    x: cap.radius / 2
                    y: cap.height - height
                    width: cap.width - cap.radius
                    height: 2
                    fill: kbd.line
                }
                Text {
                    id: name
                    anchors.centerIn: parent
                    text: modelData
                    color: kbd.ink
                    font.family: kbd.font.family
                    font.pixelSize: kbd.font.pixelSize
                    font.weight: kbd.font.weight
                    font.italic: kbd.font.italic
                    Accessible.ignored: true
                }
            }
        }
    }
}
