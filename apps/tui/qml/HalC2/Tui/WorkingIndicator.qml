import OpenTUI

// "● Working for 12s" while a turn runs (Shell.state.timeline.working). The
// host says when its time next changes; the text moves once a second, never
// between. The same clock moves the time of the subagent a finished turn waits on.
Text {
    objectName: "workingIndicator"
    readonly property var working: Shell.state.timeline ? Shell.state.timeline.working : null
    readonly property int refreshInMs: working ? working.refreshInMs
        : (Shell.state.timeline ? Shell.state.timeline.backgroundRefreshInMs : 0)
    visible: working !== null
    marginBottom: 1
    text: working ? working.text : ""

    Timer {
        interval: Math.max(1, refreshInMs)
        running: refreshInMs > 0
        onTriggered: {
            Shell.dispatch("timeline.tick")
            // The next wait can be as long as this one was, which changes no binding.
            if (refreshInMs > 0) restart()
        }
    }
}
