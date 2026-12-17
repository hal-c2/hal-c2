// A quotation set apart, as shadcn/ui's typography: a line down its start
// edge and the words in italics beside it, wrapping at its width. A screen
// reader reads it as a block quote.
//
//     Blockquote { width: parent.width; text: t`"After all," he said, "everyone enjoys a good joke."` }
//     Blockquote { text: t`Less, but better.`; ink: "#3d2b1f"; line: "#b5651d"; padding: 16; font.italic: false }
//
// What the look gives (`ink`, `line`, `muted`, `padding`, `font`) a using
// file sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Design

Item {
    id: quote

    property string text: ""
    // Who said it, under the words; nothing when empty.
    property string source: ""

    // The words' colour, the line's down the edge and the source's.
    property color ink: Look.baseContent
    property color line: Look.base300
    property color muted: Look.muted
    // Room between the line and the words.
    property real padding: 24
    // The words' type.
    property font font
    font.pixelSize: Typography.bodySize
    font.italic: true

    readonly property real bar: 2
    readonly property real gap: padding
    readonly property bool mirrored: quote.LayoutMirroring.enabled

    implicitWidth: 320
    implicitHeight: words.implicitHeight + (source.length > 0 ? 8 + who.implicitHeight : 0)

    Accessible.role: Accessible.BlockQuote
    Accessible.name: source.length > 0 ? `${text} ${source}` : text

    Rectangle {
        objectName: quote.objectName.length > 0 ? `${quote.objectName}-bar` : ""
        x: quote.mirrored ? quote.width - quote.bar : 0
        width: quote.bar
        height: quote.height
        fill: quote.line
    }
    Text {
        id: words
        objectName: quote.objectName.length > 0 ? `${quote.objectName}-words` : ""
        x: quote.mirrored ? 0 : quote.gap
        width: quote.width - quote.gap
        text: quote.text
        color: quote.ink
        font.family: quote.font.family
        font.pixelSize: quote.font.pixelSize
        font.weight: quote.font.weight
        font.italic: quote.font.italic
        lineHeight: Typography.bodyLineHeight + 4
        lineHeightMode: Text.FixedHeight
        wrap: Text.WordWrap
        Accessible.ignored: true
    }
    Text {
        id: who
        objectName: quote.objectName.length > 0 ? `${quote.objectName}-source` : ""
        visible: quote.source.length > 0
        x: words.x
        y: words.height + 8
        width: words.width
        text: `— ${quote.source}`
        color: quote.muted
        font.size: Typography.captionSize
        elide: Text.ElideRight
        Accessible.ignored: true
    }
}
