// A muted heading over a group of links in a Menu or a Sidebar.
// daisyUI's menu-title, shadcn's sidebar group label. Hidden while the
// Sidebar it is in is collapsed.
//
//     MenuTitle { text: t`Projects` }
import Ljos.Ui
import Ljos.Core
import Ljos.Layout
import "look.ts" as L

Text {
    id: title

    property L.Size size: "md"
    property bool compact: false
    property bool vertical: true
    readonly property bool inMenu: true

    visible: !compact
    leftPadding: L.padding(size) * 0.75
    topPadding: 8
    bottomPadding: 4
    color: Look.muted
    font.size: L.fontSize(size) - 2
    font.weight: Font.DemiBold
    elide: Text.ElideRight
    Layout.fillWidth: vertical
    Accessible.role: Accessible.Heading
    Accessible.name: text
}
