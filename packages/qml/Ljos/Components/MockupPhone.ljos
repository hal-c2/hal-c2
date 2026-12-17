// A phone drawn around what is put in it, to show a screen of an app on a
// page: a dark bezel, a camera at the top and a display. daisyUI's
// mockup-phone.
//
// What it holds is live: it takes clicks and the focus as anywhere else.
// It is drawn on the display's ground and clipped square, inset from the
// display's rounded corners so they stay round.
//
//     MockupPhone {
//         label: t`Home screen`
//         Text { anchors.centerIn: parent; text: t`It's Glowtime.` }
//     }
//     MockupPhone { ground: "#101820"; shell: "#333333"; bezel: 16; radius: 30 }
//
// What the look gives (`ground`, `ink`, `shell`, `line`, `bezel`,
// `radius`) a using file sets.
import Ljos.Ui
import Ljos.Core
import "look.ts" as L

Rectangle {
    id: phone

    // What a screen reader calls it.
    property string label: ""
    default property alias content: body.data
    // The display's ground; `base` follows the theme, any other colour
    // fills it.
    property L.Color color: "base"

    // The display's ground, the colour read on it, the case and the
    // camera, and the case's edge: the look's until set.
    property color ground: color === "base" ? Look.base100 : Look.fill(color)
    property color ink: Look.content(color)
    // A phone's case is dark in either mode, as daisyUI's neutral is in
    // its light and dark themes. Ljós's own neutral is the text's colour,
    // light in the dark: there the case is the canvas lifted a little
    // toward the text, as MockupCode's terminal is, so it stands off the
    // page and the display, and its edge is lifted further.
    readonly property bool inverted: !Look.named && Look.dark
    property color shell: inverted ? Look.mix(Look.base100, Look.baseContent, 0.08) : Look.fill("neutral")
    property color line: Look.mix(shell, inverted ? Look.baseContent : Look.content("neutral"), 0.15)
    // How thick the case is round the display.
    property real bezel: 10

    readonly property real screenRadius: Math.max(0, radius - bezel)
    readonly property real inset: Math.ceil(screenRadius * 0.3)
    readonly property color screen: ground
    // The size of the display.
    readonly property real screenWidth: display.width
    readonly property real screenHeight: display.height

    implicitWidth: 300
    implicitHeight: 600
    radius: 48
    fill: shell
    border.width: 4
    border.color: line

    Accessible.role: Accessible.Grouping
    Accessible.name: label

    Rectangle {
        id: display
        objectName: phone.objectName.length > 0 ? phone.objectName + "-display" : ""
        x: phone.bezel
        y: phone.bezel
        width: phone.width - 2 * phone.bezel
        height: phone.height - 2 * phone.bezel
        radius: phone.screenRadius
        fill: phone.screen
    }

    Item {
        id: body
        objectName: phone.objectName.length > 0 ? phone.objectName + "-body" : ""
        x: display.x + phone.inset
        y: display.y + phone.inset + 28
        width: display.width - 2 * phone.inset
        height: display.height - 2 * phone.inset - 28
        clip: true
    }

    // The camera, over the display.
    Rectangle {
        objectName: phone.objectName.length > 0 ? phone.objectName + "-camera" : ""
        x: (phone.width - width) / 2
        y: display.y + 10
        width: Math.min(96, display.width / 3)
        height: 26
        radius: 13
        fill: phone.shell
        Accessible.ignored: true
    }
}
