pragma Singleton
import QtQml
import HalC2.Shell

// What the app says of an agent or a thread in each state: the one place its
// word, icon, tone and motion are named, so every row that shows one agrees.
// Icons that move are "spin" (doing something now) or "pulse" (waiting on
// something that comes by itself); a state that waits for the person, or is
// over, is still. StatusIcon draws one by its key:
//
//   StatusIcon { agentState: row.agentState }
//   Text { text: AgentState.word(row.agentState); color: AgentState.color(row.agentState) }
//
// The keys are the `state` of a thread's row (Rust's `sidebar_model::state`)
// and the `agentState` of a subagent's (`summary::agent_state`). An unknown
// key, and "", is a row at rest: no word, no icon.
QtObject {
    id: states

    // word: what the row shows. spoken: what a screen reader says, where the
    // word alone does not stand on its own.
    readonly property var table: ({
            preparing: { word: qsTr("Setting up"), icon: "hourglass", motion: "pulse", tone: "quiet" },
            queued: { word: qsTr("Queued"), icon: "hourglass", motion: "pulse", tone: "quiet" },
            starting: { word: qsTr("Starting"), icon: "hourglass", motion: "pulse", tone: "quiet" },
            working: { word: qsTr("Working"), icon: "circle-dashed", motion: "spin", tone: "info" },
            waiting: { word: qsTr("Waiting"), spoken: qsTr("Waiting on background work"), icon: "pause", motion: "none", tone: "quiet" },
            approval: { word: qsTr("Needs approval"), icon: "shield", motion: "none", tone: "warning" },
            input: { word: qsTr("Needs answer"), icon: "message-circle", motion: "none", tone: "accent" },
            plan: { word: qsTr("Plan ready"), icon: "list-todo", motion: "none", tone: "accent" },
            limited: { word: qsTr("Limited"), spoken: qsTr("Stopped at a usage limit"), icon: "circle-alert", motion: "none", tone: "warning" },
            paused: { word: qsTr("Paused"), icon: "pause", motion: "none", tone: "quiet" },
            blocked: { word: qsTr("Blocked"), icon: "circle-alert", motion: "none", tone: "warning" },
            idle: { word: qsTr("Idle"), icon: "circle", motion: "none", tone: "quiet" },
            // A finished subagent's row says "Completed" instead: the scenario "A subagent's
            // status is shown in the parent" says so, and every client words it that way.
            done: { word: qsTr("Done"), icon: "circle-check", motion: "none", tone: "success" },
            failed: { word: qsTr("Failed"), icon: "circle-x", motion: "none", tone: "error" },
            stopped: { word: qsTr("Stopped"), icon: "square", motion: "none", tone: "quiet" },
            offline: { word: qsTr("Offline"), icon: "cloud", motion: "none", tone: "quiet" },
            moving: { word: qsTr("Moving"), icon: "arrow-right-left", motion: "pulse", tone: "quiet" },
            woke: { word: qsTr("Woke"), spoken: qsTr("Woke from snooze"), icon: "alarm-clock", motion: "none", tone: "warning" }
        })

    function word(state) {
        return table[state]?.word ?? "";
    }
    function spoken(state) {
        return table[state]?.spoken ?? word(state);
    }
    function icon(state) {
        return table[state]?.icon ?? "";
    }
    function motion(state) {
        return table[state]?.motion ?? "none";
    }
    function color(state) {
        switch (table[state]?.tone) {
        case "info":
            return Theme.palette.color("info", "#38bdf8");
        case "warning":
            return Theme.palette.color("warningForeground", "#f59e0b");
        case "accent":
            return Theme.palette.color("accent", "#818cf8");
        case "success":
            return Theme.palette.color("success", "#34d399");
        case "error":
            return Theme.palette.color("errorForeground", "#f87171");
        }
        return Theme.palette.color("inkTertiary", "#8b919e");
    }
}
