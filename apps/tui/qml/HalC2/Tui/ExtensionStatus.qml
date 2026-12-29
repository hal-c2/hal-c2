import OpenTUI

// What the agent's extensions say of themselves (Shell.state.extensionStatus), a row each,
// at the foot of the conversation: right above the prompt, at the timeline's width.
Item {
    id: panel
    objectName: "extensionStatus"

    visible: Shell.state.extensionStatus.length > 0
    flexDirection: "column"
    flexShrink: 0
    width: Shell.state.timeline.width
    alignSelf: Shell.state.timeline.align
    paddingX: 1

    Repeater {
        model: Shell.state.extensionStatus
        delegate: Text {
            height: 1
            flexShrink: 0
            wrapMode: "none"
            truncate: true
            text: modelData
            color: Theme.colors.dim
        }
    }
}
