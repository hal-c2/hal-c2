import OpenTUI

// What the agent's extensions say of themselves (Shell.state.extensionStatus), a row each,
// at the foot of the conversation: right above the prompt, at the timeline's width. It takes
// four rows at most, and no more than `room`; what does not fit is counted.
Rectangle {
    id: panel
    objectName: "extensionStatus"
    // Over the row the timeline draws even when it is left none.
    color: Theme.colors.bg
    readonly property var statuses: Shell.state.extensionStatus
    // The rows the pane has for it.
    property int room: 4
    readonly property int rows: Math.max(0, Math.min(4, room))
    // A single row has the first status and the count; more keep a row for the count.
    readonly property int whole: statuses.length <= rows ? statuses.length : rows > 1 ? rows - 1 : rows
    readonly property int unlisted: statuses.length - whole

    visible: whole > 0
    flexDirection: "column"
    flexShrink: 0
    width: Shell.state.timeline.width
    alignSelf: Shell.state.timeline.align
    paddingX: 1

    Repeater {
        model: panel.statuses.slice(0, panel.whole)
        delegate: Item {
            flexDirection: "row"
            height: 1
            flexShrink: 0
            Text {
                flexShrink: 1
                wrapMode: "none"
                truncate: true
                text: modelData
                color: Theme.colors.dim
            }
            Text {
                visible: panel.rows === 1 && panel.unlisted > 0
                flexShrink: 0
                wrapMode: "none"
                text: " · +" + panel.unlisted + " more"
                color: Theme.colors.dim
            }
        }
    }
    Text {
        visible: panel.rows > 1 && panel.unlisted > 0
        height: 1
        flexShrink: 0
        wrapMode: "none"
        text: "+" + panel.unlisted + " more statuses"
        color: Theme.colors.dim
    }
}
