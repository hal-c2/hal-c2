// The foot of a page: the name of the site and a line about it, columns of
// links under their titles, and a note (the copyright) under them. daisyUI's
// footer (footer-title, footer-horizontal, footer-center).
//
// Its columns stand side by side where they fit and one under another in a
// narrow window (below `breakpoint`); `centered` puts everything in the
// middle, for a short footer of a few links.
//
//     Footer {
//         label: t`Site`
//         brand: [Text { text: t`Acme Industries` }]
//         note: t`© 2026 Acme Industries`
//         FooterColumn {
//             title: t`Company`
//             FooterLink { text: t`About us` }
//             FooterLink { text: t`Jobs` }
//         }
//     }
//
// Its fill, its text, the rule over the note, the space around it all,
// the gap between its columns and the note's type (`ground`, `ink`,
// `line`, `padding`, `spacing`, `font`) a using file sets; its columns
// and links take its ink.
import Ljos.Ui
import Ljos.Core
import Ljos.Layout
import "look.ts" as L

Rectangle {
    id: foot

    // What a screen reader calls it.
    property string label: ""
    // What stands first: a logo, the site's name, a line about it.
    property alias brand: brandColumn.data
    default property alias content: columns.data
    // A line under it all: the copyright, say.
    property string note: ""
    // Everything in the middle, for a short footer.
    property bool centered: false
    // `base` is the second ground (base-200); any other colour fills it.
    property L.Color color: "base"
    // Below this width the columns stand one under another.
    property real breakpoint: 640

    readonly property bool horizontal: width >= breakpoint
    // The space around it all, and between its columns: wider where they
    // stand side by side.
    property real padding: horizontal ? 40 : 24
    property real spacing: horizontal ? 40 : 24
    // Its fill, its text and links, and the rule over the note: from
    // `color` until set.
    property color ground: color === "base" ? Look.base200 : Look.fill(color)
    property color ink: color === "base" ? Look.baseContent : Look.content(color)
    property color line: color === "base" ? Look.base300 : rgba(ink.r, ink.g, ink.b, 0.2)
    // The note's type.
    property font font
    font.pixelSize: 13

    implicitWidth: 720
    implicitHeight: all.implicitHeight + 2 * padding
    fill: ground

    Accessible.role: Accessible.Grouping
    Accessible.name: label

    Column {
        id: all
        x: foot.padding
        y: foot.padding
        width: foot.width - 2 * foot.padding
        spacing: 24

        Box {
            id: top
            direction: foot.horizontal && !foot.centered ? Box.Row : Box.Column
            width: all.width
            spacing: foot.spacing

            Column {
                id: brandColumn
                visible: children.length > 0
                spacing: 8
                width: foot.horizontal && !foot.centered ? Math.min(280, all.width / 3) : all.width
            }
            Box {
                id: columns
                direction: foot.horizontal || foot.centered ? Box.Row : Box.Column
                spacing: foot.spacing
                Layout.alignment: foot.centered ? Align.HCenter : Align.Left
            }
        }

        Rectangle {
            visible: foot.note.length > 0
            width: all.width
            height: Math.max(Look.border, 1)
            fill: foot.line
        }
        Text {
            visible: foot.note.length > 0
            width: all.width
            text: foot.note
            color: foot.ink
            opacity: 0.7
            font: foot.font
            wrap: Text.WordWrap
            align: foot.centered ? Text.AlignHCenter : Text.AlignLeft
        }
    }

    // The links take the footer's ink, on a coloured footer.
    function spread(): void {
        for (const col of columns.children) {
            if (typeof col !== "object" || col === null || !("inFooter" in col))
                continue
            col.ink = foot.ink
            col.centered = foot.centered
        }
    }
    onInkChanged: spread()
    onCenteredChanged: spread()
    Component.onCompleted: spread()
}
