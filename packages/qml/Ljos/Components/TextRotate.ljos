// Words that take turns in one place, as daisyUI's text-rotate: every
// `interval` the next rolls up in place of the last; with reduced motion it
// fades in where the last was. It waits while the pointer is over it, and
// stops when it is not shown. As wide as its longest word, so what is
// beside it stays put. A screen reader reads every word at once, rather
// than one that changes under it.
//
//     Row { Text { text: t`Made for ` } TextRotate { words: [t`designers`, t`teams`, t`agents`] } }
//
//     TextRotate { words: [t`fast`, t`small`]; ink: "#0e7c66"; font.pixelSize: 24 }
//
// What the look gives (`ink`, `font`) a using file sets; `fontSize` and
// `fontWeight` are the font's until it is set.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Layout
import "look.ts" as L

Item {
    id: root

    property list<string> words: []
    // How long each word stays, in milliseconds.
    property int interval: 2000
    // The word it shows, from 0; it moves on by itself while it runs.
    property int current: 0
    property bool running: visible
    property L.Color color: "base"
    property real fontSize: Typography.bodySize
    property int fontWeight: Font.DemiBold

    readonly property string word: words[current] ?? ""
    property color ink: color === "base" ? Look.baseContent : Look.ink(color, 4.5)
    readonly property bool paused: hover.hovered
    // Whether it is moving on by itself now.
    readonly property bool turning: running && !paused && words.length > 1
    // Whether a change rolls, or with reduced motion fades.
    readonly property bool rolling: !Motion.reduced
    // The words' type.
    property font font
    font.pixelSize: fontSize
    font.weight: fontWeight

    implicitWidth: widest.implicitWidth
    implicitHeight: roll.implicitHeight

    Accessible.role: Accessible.StaticText
    Accessible.name: words.join(", ")

    Hover { id: hover }

    Timer {
        interval: root.interval
        repeat: true
        running: root.turning
        onTriggered: root.current = (root.current + 1) % root.words.length
    }

    // The words, where nothing shows: a column as wide as the longest.
    Column {
        id: widest
        visible: false
        Repeater {
            model: root.words
            Text {
                required property string modelData
                text: modelData
                font.family: root.font.family
                font.pixelSize: root.font.pixelSize
                font.weight: root.font.weight
                font.italic: root.font.italic
                Accessible.ignored: true
            }
        }
    }

    Roll {
        id: roll
        objectName: root.objectName.length > 0 ? `${root.objectName}-word` : ""
        width: root.width
        text: root.word
        align: root.LayoutMirroring.enabled ? Text.AlignRight : Text.AlignLeft
        color: root.ink
        font.family: root.font.family
        font.pixelSize: root.font.pixelSize
        font.weight: root.font.weight
        font.italic: root.font.italic
    }
}
