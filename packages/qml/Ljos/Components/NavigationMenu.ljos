// The links across the top of a site, where some open a panel of links
// with a line about each: Products, Docs, Pricing… shadcn's navigation
// menu, daisyUI's mega menu.
//
// Put NavigationItems (a title that opens a panel) and MenuLinks (a plain
// link) in it. Pointing at a title opens its panel after a moment, or at
// once while another is open; a click, Space or the down arrow opens it
// too and the keyboard goes into it, Escape gives it back; the left and
// right arrows go from title to title.
//
//     NavigationMenu {
//         label: t`Main`
//         NavigationItem {
//             title: t`Docs`
//             NavigationLink { text: t`Introduction`; description: t`What it is and how it fits.` }
//         }
//         MenuLink { text: t`Pricing` }
//     }
//
// The gap between its titles is `spacing`; each NavigationItem and
// NavigationLink takes its own colours and measures.
import Ljos.Ui
import Ljos.Core
import Ljos.Layout
import "look.ts" as L

Item {
    id: nav

    // What a screen reader calls it.
    property string label: ""
    property L.Size size: "md"
    default property alias content: row.data

    // The item whose panel is open, or -1; the items watch it.
    property int openIndex: -1
    // The title the arrow keys took the keyboard to, or -1.
    property int focusIndex: -1
    readonly property bool inNavigation: true
    // The gap between its titles.
    property real spacing: 4

    implicitWidth: row.implicitWidth
    implicitHeight: L.fieldHeight(size)

    Accessible.role: Accessible.List
    Accessible.name: label

    Row {
        id: row
        height: nav.height
        spacing: nav.spacing
    }

    // Tells each item its place and which is open or has the keyboard, and
    // lays plain links along the row.
    function spread(): void {
        const items = row.children.filter(c => typeof c === "object" && c !== null && ("inNavigationItem" in c || "inMenu" in c))
        for (let i = 0; i < items.length; i++) {
            const c = items[i]
            if (typeof c !== "object" || c === null)
                continue
            if ("inMenu" in c) {
                c.vertical = false
                c.size = nav.size
            }
            if (!("inNavigationItem" in c))
                continue
            c.index = i
            c.count = items.length
            c.size = nav.size
            c.openIndex = nav.openIndex
            c.focusIndex = nav.focusIndex
        }
    }
    onOpenIndexChanged: spread()
    onFocusIndexChanged: spread()
    onSizeChanged: spread()
    Component.onCompleted: spread()
}
