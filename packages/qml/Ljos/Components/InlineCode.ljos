// A bit of code in among words, as shadcn/ui's typography: monospace on a
// faint ground, so `npm install` stands apart from what is round it.
//
//     Row { Text { text: t`Run ` } InlineCode { text: "mise run setup" } }
//     InlineCode { text: "ls"; ground: "#002b36"; ink: "#93a1a1"; radius: 0; padding: 6 }
//
// What the look gives (`ground`, `ink`, `radius`, `padding`, `font`) a
// using file sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Design

Rectangle {
    id: code

    property string text: ""
    // A little of the text in the base, so it shows on every base.
    property color ground: Look.mix(Look.base100, Look.baseContent, 0.07)
    property color ink: Look.baseContent
    // Room at either side of the code; above and below it stays 2.
    property real padding: 5
    // The code's type.
    property font font
    font.family: "monospace"
    font.pixelSize: Typography.bodySize - 1
    font.weight: Font.DemiBold

    implicitWidth: mark.implicitWidth + 2 * padding
    implicitHeight: mark.implicitHeight + 2 * 2
    radius: 4
    fill: ground

    Accessible.role: Accessible.StaticText
    Accessible.name: text

    Text {
        id: mark
        x: code.padding
        y: (code.height - height) / 2
        text: code.text
        color: code.ink
        font.family: code.font.family
        font.pixelSize: code.font.pixelSize
        font.weight: code.font.weight
        font.italic: code.font.italic
        Accessible.ignored: true
    }
}
