// A Lucide mark by name, drawn as a stroke in any colour and size: the
// marks of Ljos.Controls' Icon, and the few more these components draw
// (glyphs.ts). Paths are Lucide's (ISC, LICENSES/lucide.txt).
//
//     Glyph { name: "calendar"; size: 16; color: Look.muted }
import Ljos.Ui
import Ljos.Core
import Ljos.Controls
import "glyphs.ts" as Glyphs

Item {
    id: glyph

    property string name: ""
    property real size: 16
    property color color: Look.baseContent
    property real strokeWidth: size <= 12 ? 2 : size <= 16 ? 1.75 : 1.5
    // Filled with its colour as well as drawn (a star given, say).
    property bool filled: false

    readonly property string own: Glyphs.path(name)

    implicitWidth: size
    implicitHeight: size
    // A mark beside a label says nothing the label does not.
    Accessible.ignored: true

    Icon {
        visible: glyph.own.length === 0
        name: glyph.own.length === 0 ? glyph.name : ""
        size: glyph.size
        color: glyph.color
        strokeWidth: glyph.strokeWidth
        filled: glyph.filled
    }

    Shape {
        visible: glyph.own.length > 0
        width: 24
        height: 24
        transform: Scale {
            xScale: glyph.size / 24
            yScale: glyph.size / 24
        }
        ShapePath {
            strokeColor: glyph.color
            strokeWidth: glyph.strokeWidth
            fillColor: glyph.filled ? glyph.color : rgba(0, 0, 0, 0)
            capStyle: ShapePath.RoundCap
            joinStyle: ShapePath.RoundJoin
            PathSvg { path: glyph.own }
        }
    }
}
