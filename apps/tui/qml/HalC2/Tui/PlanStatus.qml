import OpenTUI

// The plan's progress (Shell.state.planStatus), under the timeline at its
// width: the agent's step list as it works through it, and the thread an
// implemented plan went to (a click opens it). The host styles the lines. In less `room` than
// they take, steps are left out and counted: the finished ones first, then the last ones.
Rectangle {
    id: panel
    objectName: "planStatus"
    // Over the row the timeline draws even when it is left none.
    color: Theme.colors.bg
    readonly property var plan: Shell.state.planStatus

    // The rows the pane has for it.
    property int room: 1000
    readonly property var drawn: shown(plan, room)
    readonly property int rows: drawn.length

    function shown(plan, room) {
        if (plan === null || room < 1) return []
        const lines = plan.lines
        if (lines.length <= room) return lines
        const steps = plan.steps.length
        const count = (missing) => ({ text: "+" + missing + " more step" + (missing === 1 ? "" : "s"), action: "", payload: null })
        // The heading is above the steps, the thread the plan went to below them.
        const below = steps > 0 && room > 3 ? lines.slice(steps + 1) : []
        if (steps === 0) return lines.slice(0, room)
        if (room === 1) return [Object.assign({}, lines[0], { rest: " · +" + steps + (steps === 1 ? " step" : " steps") })]
        const fits = room - 2 - below.length
        const open = plan.steps.findIndex(step => step.status !== "completed")
        const from = Math.min(Math.max(0, open), steps - fits)
        return [lines[0], ...lines.slice(1 + from, 1 + from + fits), count(steps - fits), ...below]
    }

    visible: rows > 0
    flexDirection: "column"
    flexShrink: 0
    width: Shell.state.timeline.width
    alignSelf: Shell.state.timeline.align
    paddingX: 1

    Repeater {
        model: panel.drawn
        delegate: Item {
            flexDirection: "row"
            height: 1
            flexShrink: 0
            Text {
                flexShrink: 1
                wrapMode: "none"
                truncate: true
                text: modelData.text
                color: Theme.colors.dim
                onMouseDown: if (modelData.action !== "") Shell.dispatch(modelData.action, modelData.payload)
            }
            // A single row has the heading and the count.
            Text {
                visible: !!modelData.rest
                flexShrink: 0
                wrapMode: "none"
                text: modelData.rest ?? ""
                color: Theme.colors.dim
            }
        }
    }
}
