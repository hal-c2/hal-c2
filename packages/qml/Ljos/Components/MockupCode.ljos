// A terminal or an editor drawn around lines of code, to show them on a
// page: three dots over the lines, each after its prompt or its number,
// and some lit. daisyUI's mockup-code.
//
// A screen reader reads it as one text, the lines without their prompts.
//
//     MockupCode {
//         prefix: "$"
//         code: "npm i daisyui\ninstalling...\nDone!"
//         highlights: [2]
//         highlightColor: "success"
//     }
//     MockupCode { code: "ls"; ground: "#002b36"; ink: "#93a1a1"; padding: 12; font.pixelSize: 16 }
//
// What the look gives (`ground`, `ink`, `dots`, `radius`, `padding`,
// `font`) a using file sets, and a line is replaced whole (`delegate`).
import Ljos.Ui
import Ljos.Core
import Ljos.Layout
import "look.ts" as L

Rectangle {
    id: frame

    // What a screen reader calls it.
    property string label: ""
    // The lines, one to a line of the string.
    property string code: ""
    // Drawn before every line: a prompt such as "$" or ">".
    property string prefix: ""
    // Each line numbered instead of prompted.
    property bool numbered: false
    // The indexes of the lines that are lit, from 0.
    property list<int> highlights: []
    property L.Color highlightColor: "warning"
    property L.Color color: "neutral"

    readonly property list<string> lines: code.length > 0 ? code.split("\n") : []
    // Its ground, the code's colour and the three dots: the look's for
    // `color` until set; a prompt or a number is between the two.
    // A terminal is dark in either mode, as daisyUI's neutral is in its
    // light and dark themes. Ljós's own neutral is the text's colour,
    // light in the dark, and its canvas is near black already: there the
    // ground is the canvas lifted a little toward the text, so the block
    // stands off the page, and the code is in the text's colour.
    readonly property bool inverted: color === "neutral" && !Look.named && Look.dark
    property color ground: inverted ? Look.mix(Look.base100, Look.baseContent, 0.08) : Look.fill(color)
    property color ink: inverted ? Look.baseContent : Look.content(color)
    property color dots: Look.mix(ground, ink, 0.3)
    // How far the dots and the lines are set in from its start edge.
    property real padding: 20
    // The code's type, and its prompts' and numbers'.
    property font font
    font.family: "monospace"
    font.pixelSize: 14
    readonly property real gutter: numbered ? 16 + 9 * String(lines.length).length : prefix.length > 0 ? 16 + 9 * prefix.length : 0

    // One line, given its place (`index`) and its text (`modelData`);
    // `highlights` says whether it is lit.
    property Component delegate: Component {
        Rectangle {
            id: line
            required property int index
            required property string modelData
            readonly property bool lit: frame.highlights.indexOf(index) >= 0
            objectName: frame.objectName.length > 0 ? frame.objectName + "-line-" + index : ""
            width: frame.width
            height: words.implicitHeight + 4
            fill: lit ? Look.fill(frame.highlightColor) : frame.ground

            Text {
                x: frame.padding
                width: frame.gutter
                y: 2
                visible: frame.gutter > 0
                text: frame.numbered ? String(line.index + 1) : frame.prefix
                elide: Text.ElideRight
                color: line.lit ? Look.content(frame.highlightColor) : Look.mix(frame.ground, frame.ink, 0.5)
                font.family: frame.font.family
                font.pixelSize: frame.font.pixelSize
                font.weight: frame.font.weight
                font.italic: frame.font.italic
            }
            Text {
                id: words
                x: frame.padding + frame.gutter
                y: 2
                text: line.modelData
                color: line.lit ? Look.content(frame.highlightColor) : frame.ink
                font.family: frame.font.family
                font.pixelSize: frame.font.pixelSize
                font.weight: frame.font.weight
                font.italic: frame.font.italic
            }
        }
    }

    // Code is not wrapped: a line longer than it is wide is cut off.
    implicitWidth: 480
    clip: true
    implicitHeight: column.y + column.implicitHeight + 20
    radius: Look.radiusBox
    fill: ground

    Accessible.role: Accessible.Grouping
    Accessible.name: label
    Accessible.description: code

    WindowDots {
        objectName: frame.objectName.length > 0 ? frame.objectName + "-dots" : ""
        color: frame.dots
        x: frame.padding
        y: 18
    }

    Column {
        id: column
        objectName: frame.objectName.length > 0 ? frame.objectName + "-lines" : ""
        y: 48
        width: frame.width
        Accessible.ignored: true

        Repeater {
            model: frame.lines
            delegate: frame.delegate
        }
    }
}
