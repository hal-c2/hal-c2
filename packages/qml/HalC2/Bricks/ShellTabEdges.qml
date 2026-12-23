import QtQuick
import HalC2.Shell

// The ends of a strip of tabs that scrolls sideways. Declare it inside the
// strip with `target: <the strip>` and `surface: <the strip's colour>`. Tabs
// fade out at an end where more follow, so a cut title reads as a strip that
// goes on, and a mouse's wheel scrolls it. Clicks pass through to the tabs.
Item {
    id: edges

    required property Flickable target
    required property color surface
    readonly property real reach: Theme.space.lg

    // Scrolls so that `tab`, a child of the strip's content, is whole, and
    // clear of the fades where the strip has the room.
    function reveal(tab) {
        const first = target.originX;
        const last = first + target.contentWidth - target.width;
        const clear = Math.max(0, Math.min(reach, (target.width - tab.width) / 2));
        let to = target.contentX;
        if (tab.x + tab.width + clear > to + target.width)
            to = tab.x + tab.width + clear - target.width;
        // Last, so a tab wider than the strip shows its start.
        if (tab.x - clear < to)
            to = tab.x - clear;
        target.contentX = Math.max(first, Math.min(to, last));
    }

    // On the strip itself, not its content, so it stays put as tabs scroll.
    parent: target
    anchors.fill: parent
    z: 1

    WheelHandler {
        onWheel: event => {
            const delta = event.angleDelta.x !== 0 ? event.angleDelta.x : event.angleDelta.y;
            const first = edges.target.originX;
            edges.target.contentX = Math.max(first, Math.min(first + edges.target.contentWidth - edges.target.width, edges.target.contentX - delta / 2));
        }
    }

    Rectangle {
        objectName: "tabsGoOnLeft"
        anchors.left: parent.left
        width: edges.reach
        height: parent.height
        visible: !edges.target.atXBeginning
        gradient: Gradient {
            orientation: Gradient.Horizontal
            GradientStop { position: 0; color: edges.surface }
            GradientStop { position: 1; color: Qt.alpha(edges.surface, 0) }
        }
    }

    Rectangle {
        objectName: "tabsGoOnRight"
        anchors.right: parent.right
        width: edges.reach
        height: parent.height
        visible: !edges.target.atXEnd
        gradient: Gradient {
            orientation: Gradient.Horizontal
            GradientStop { position: 0; color: Qt.alpha(edges.surface, 0) }
            GradientStop { position: 1; color: edges.surface }
        }
    }
}
