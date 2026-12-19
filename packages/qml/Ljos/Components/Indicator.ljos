// A mark on a corner or an edge of something, as daisyUI's indicator: a
// count on an inbox's button, a dot on an avatar, a badge on a card. The
// mark's centre sits on the edge, at the top end unless placed elsewhere;
// `start` and `end` follow the reading direction. What it marks goes in
// as its content, the mark in `mark`.
//
//     Indicator {
//         mark: Badge { text: "12"; color: "error"; size: "sm" }
//         Button { text: t`Inbox`; iconName: "inbox" }
//     }
import Ljos.Ui
import Ljos.Core
import "indicator.ts" as I

Item {
    id: indicator

    property I.Horizontal horizontal: "end"
    property I.Vertical vertical: "top"
    // Moves the mark in from the corner, toward the middle, by this much;
    // a round target (an avatar) wants its mark on the curve, not out at
    // the corner of its box.
    property real inset: 0
    default property alias content: body.data
    property alias mark: holder.data

    readonly property real markX: holder.x
    readonly property real markY: holder.y

    implicitWidth: body.childrenRect.width
    implicitHeight: body.childrenRect.height

    Item {
        id: body
        width: indicator.width
        height: indicator.height
    }
    Item {
        id: holder
        readonly property real ax: I.across(indicator.horizontal, indicator.LayoutMirroring.enabled)
        readonly property real ay: I.down(indicator.vertical)
        width: childrenRect.width
        height: childrenRect.height
        z: 1
        x: ax * indicator.width - width / 2 + (ax < 0.5 ? indicator.inset : ax > 0.5 ? -indicator.inset : 0)
        y: ay * indicator.height - height / 2 + (ay < 0.5 ? indicator.inset : ay > 0.5 ? -indicator.inset : 0)
    }
}
