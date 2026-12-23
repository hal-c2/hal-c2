import QtQuick
import HalC2.Shell

// A ShellIcon that moves while something is under way, and the only thing in
// the app that does: "spin" turns it (working), "pulse" breathes it (waiting
// on something that comes by itself), "none" holds it still. `agentState`
// takes the icon, colour and motion from AgentState; any of them can still be
// set. All of them step by ActivityBeat. Nothing moves while the system or
// the "Reduce motion" setting asks for less motion. In a ListView, `listRow`
// is the row it is in: a row scrolled out of view, or kept to be used again,
// still says it is visible.
Item {
    id: status

    // A key of AgentState, for an agent's or a thread's state.
    property string agentState: ""
    property string name: AgentState.icon(agentState)
    property real size: Theme.icon.md
    property color color: agentState.length > 0 ? AgentState.color(agentState) : Theme.palette.color("text", "#e4e4e7")
    property string motion: AgentState.motion(agentState)
    property Item listRow: null

    // The row is asked last, so only an icon that would move follows the scroll.
    readonly property bool moving: motion !== "none" && name.length > 0 && visible && !Terminals.reduceMotion && inView(listRow)
    // 1 full and at rest, 0 at the end of breathing out.
    readonly property real breath: moving && motion === "pulse" ? 0.5 + 0.5 * Math.cos(ActivityBeat.step * Math.PI / 12) : 1
    // Whether ActivityBeat counts this icon.
    property bool counted: false
    // Whether the list keeps the row to use again, showing nothing.
    property bool pooled: false

    function inView(row) {
        const list = row?.ListView.view ?? null;
        return list === null || !pooled && row.y < list.contentY + list.height && row.y + row.height > list.contentY;
    }

    function count(on) {
        if (on === counted)
            return;
        counted = on;
        ActivityBeat.moving += on ? 1 : -1;
    }

    implicitWidth: size
    implicitHeight: size
    Accessible.ignored: true
    onMovingChanged: count(moving)
    Component.onCompleted: count(moving)
    Component.onDestruction: count(false)

    Connections {
        target: status.listRow?.ListView ?? null
        function onPooled() {
            status.pooled = true;
        }
        function onReused() {
            status.pooled = false;
        }
    }

    ShellIcon {
        objectName: "statusGlyph"
        anchors.centerIn: parent
        name: status.name
        size: status.size
        color: status.color
        // 15 degrees a step: less than half the gap between circle-dashed's
        // eight dashes, so it never seems to turn backwards.
        rotation: status.moving && status.motion === "spin" ? ActivityBeat.step * 15 : 0
        // Never fainter than 0.8: the quiet tone is under 3:1 on the light
        // sidebar below 0.75, so the size carries the rest of the breath.
        opacity: 0.8 + 0.2 * status.breath
        scale: 0.8 + 0.2 * status.breath
    }
}
