// A column of a Footer: its title over its links. daisyUI's footer `nav`
// with a `footer-title`.
//
//     FooterColumn {
//         title: t`Legal`
//         FooterLink { text: t`Terms of use` }
//         FooterLink { text: t`Privacy policy` }
//     }
//
// Its title's type is `font`; the gap under the title is `spacing` and
// between its links `linkSpacing`.
import Ljos.Ui
import Ljos.Core
import Ljos.Layout

Column {
    id: column

    property string title: ""
    default property alias content: links.data
    // Set by the Footer it is in.
    property color ink: Look.baseContent
    property bool centered: false
    readonly property bool inFooter: true
    // The title's type.
    property font font
    font.pixelSize: 13
    font.weight: Font.DemiBold
    font.letterSpacing: 0.5
    // The gap between its links.
    property real linkSpacing: centered ? 16 : 8

    spacing: 10

    Accessible.role: Accessible.List
    Accessible.name: title

    Text {
        visible: column.title.length > 0
        text: column.title.toUpperCase()
        color: column.ink
        opacity: 0.6
        font: column.font
        Accessible.role: Accessible.Heading
        Accessible.name: column.title
        Layout.alignment: column.centered ? Align.HCenter : Align.Left
    }
    Box {
        id: links
        direction: column.centered ? Box.Row : Box.Column
        spacing: column.linkSpacing
        Layout.alignment: column.centered ? Align.HCenter : Align.Left
    }

    function spread(): void {
        for (const c of links.children) {
            if (typeof c === "object" && c !== null && "inFooterColumn" in c)
                c.ink = column.ink
        }
    }
    onInkChanged: spread()
    Component.onCompleted: spread()
}
