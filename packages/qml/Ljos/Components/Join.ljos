// Buttons, toggles, fields and selects pressed together into one, as
// daisyUI's join and shadcn's button group: only the outer corners are
// round and the edges between them are shared. Each child that has a
// `joint` (Button, Toggle) is told its place; `vertical` stands the row up.
// A screen reader reads a group named by `label`.
//
//     Join { label: t`Pages`; Button { text: "1" } Button { text: "2" } Button { text: "3" } }
import Ljos.Ui
import Ljos.Core
import Ljos.Layout
import "look.ts" as L

Grid {
    id: join

    // What a screen reader calls the group.
    property string label: ""
    property bool vertical: false

    // How many children show; set by relink.
    property int shown: 0

    columns: vertical ? 1 : Math.max(shown, 1)
    // The shared edges lie on one another.
    columnSpacing: -Math.max(Look.border, 1)
    rowSpacing: -Math.max(Look.border, 1)

    Accessible.role: Accessible.Grouping
    Accessible.name: label

    function relink(): void {
        const items: unknown[] = []
        for (const c of join.children) {
            if (typeof c === "object" && c !== null && "visible" in c && c.visible === true) items.push(c)
        }
        join.shown = items.length
        for (let i = 0; i < items.length; i++) {
            const item = items[i]
            if (typeof item === "object" && item !== null && "joint" in item && "jointVertical" in item) {
                item.joint = L.jointAt(i, items.length)
                item.jointVertical = join.vertical
            }
        }
    }
    onChildrenChanged: relink()
    onVerticalChanged: relink()
    Component.onCompleted: relink()
}
