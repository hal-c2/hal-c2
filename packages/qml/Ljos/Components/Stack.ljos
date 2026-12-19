// Things laid one on another, as daisyUI's stack: the first on top, the
// next two peeking out behind it, each a little narrower, toward the bottom
// (or `top`, `start`, `end`). A pile of cards, of notifications, of
// pictures. What is on top takes the pointer; those behind show only their
// edge. `front` puts another on top, for an app that deals through them.
//
//     Stack {
//         width: 320; height: 120
//         Card { title: t`Newest` }
//         Card { title: t`Older` }
//         Card { title: t`Oldest` }
//     }
//
// DECISION: nothing moves; one shown on top in place of another is the
// app's to animate, so reduced motion has nothing to take out.
import Ljos.Ui
import Ljos.Core

Item {
    id: stack

    // Which side the ones behind peek out of: "bottom", "top", "start" or "end".
    property string placement: "bottom"
    // How far each one behind peeks out, and how much narrower it is on
    // each side.
    property real step: 8
    // The one on top, from 0; the ones after it are behind it in order,
    // and those before it go round to the back.
    property int front: 0
    // What a screen reader calls the pile.
    property string label: ""
    default property alias items: layer.data

    readonly property int count: layer.children.length
    // How many show: the top one and two behind it.
    readonly property int shown: Math.min(count, 3)
    readonly property bool across: placement === "start" || placement === "end"
    // Which way, in pixels from the left or top, the ones behind go.
    readonly property bool toFar: placement === "bottom"
        || placement === "end" && !stack.LayoutMirroring.enabled
        || placement === "start" && stack.LayoutMirroring.enabled

    implicitWidth: 240 + (across ? 2 * step : 0)
    implicitHeight: 120 + (across ? 0 : 2 * step)

    Accessible.role: Accessible.Grouping
    Accessible.name: label

    // How deep the child at `index` lies: 0 on top.
    function depthOf(index: int): int {
        return count > 0 ? (index - front % count + count) % count : 0
    }

    // Whether a child is an item, to be placed (a Timer is not).
    function isItem(child: unknown): child is Item {
        return typeof child === "object" && child !== null && "z" in child && "width" in child
    }

    // Places every child: each fills the stack less the room the ones
    // behind take, set back by its depth and narrower by it.
    function arrange() {
        const room = (shown - 1) * step
        for (let index = 0; index < count; index++) {
            const child = layer.children[index]
            if (!isItem(child))
                continue
            const depth = depthOf(index)
            const back = Math.min(depth, 2)
            const away = toFar ? back * step : room - back * step
            child.visible = depth < 3
            child.z = count - depth
            if (across) {
                child.x = away
                child.y = back * step
                child.width = width - room
                child.height = height - 2 * back * step
            } else {
                child.x = back * step
                child.y = away
                child.width = width - 2 * back * step
                child.height = height - room
            }
        }
    }

    onWidthChanged: arrange()
    onHeightChanged: arrange()
    onFrontChanged: arrange()
    onPlacementChanged: arrange()
    onStepChanged: arrange()
    LayoutMirroring.onEnabledChanged: arrange()
    Component.onCompleted: arrange()

    Item {
        id: layer
        width: stack.width
        height: stack.height
        onChildrenChanged: stack.arrange()
    }
}
