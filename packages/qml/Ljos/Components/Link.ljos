// A link, as daisyUI's link: underlined text in the look's colour that
// goes somewhere when pressed. With `href` it opens that address in the
// browser; without, `clicked` is the app's to act on. Tab reaches it, Enter
// and Space press it, and a screen reader reads it as a link with its text.
//
//     Link { text: t`Read the docs`; href: "https://ljos.dev/docs" }
//     Link { text: t`Forgot your password?`; underline: "hover"; onClicked: page.reset() }
//
//     Link { text: t`Docs`; ink: "#0e7c66"; font.weight: Font.Bold }
//
// What the look gives (`ink`, `font`) a using file sets; `fontSize` is the
// font's size until `font.pixelSize` is set.
//
// It stands on its own; a link inside a run of words is the text's own
// (a Text in StyledText with an <a>).
import Ljos.Ui
import Ljos.Core
import Ljos.Controls
import Ljos.Design
import "look.ts" as L
import "typography.ts" as T

AbstractButton {
    id: link

    // Where it goes; empty leaves it to `clicked`.
    property url href: ""
    property L.Color color: "base"
    // When the line shows: "always", or "hover" (and with the keyboard on it).
    property T.Underline underline: "always"
    property real fontSize: Typography.bodySize

    property color ink: color === "base" ? Look.baseContent : Look.ink(color, 4.5)
    readonly property bool underlined: underline !== "hover" || hovered || visualFocus

    hoverEnabled: true
    focusPolicy: FocusPolicy.Strong
    padding: 0
    font.pixelSize: fontSize
    implicitWidth: label.implicitWidth
    implicitHeight: label.implicitHeight
    opacity: enabled ? (pressed ? 0.7 : 1) : 0.5

    Accessible.role: Accessible.Link
    Accessible.name: text

    // Enter is a link's own key: a button takes only Space, and leaves
    // Return to what it is in, but a link goes on Return too.
    Keys.onReturnPressed: link.click()
    Keys.onEnterPressed: link.click()

    onClicked: {
        if (`${href}`.length > 0)
            App.openUrlExternally(href)
    }

    contentItem: Text {
        id: label
        text: link.text
        color: link.ink
        font.family: link.font.family
        font.pixelSize: link.font.pixelSize
        font.weight: link.font.weight
        font.italic: link.font.italic
        font.underline: link.underlined
        elide: Text.ElideRight
        Accessible.ignored: true
    }

    background: Item {
        // The keyboard's place, around the text.
        Rectangle {
            anchors.fill: parent
            anchors.margins: -3
            radius: 4
            fill: "transparent"
            border.width: 2
            border.color: Look.focusRing
            visible: link.visualFocus
        }
    }
}
