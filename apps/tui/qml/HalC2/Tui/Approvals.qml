import OpenTUI

// Pending approvals (Shell.state.approvals) with no call on a loaded row to be
// answered on, under the timeline at its width.
// The selected one says what kind of permission it wants and answers to the
// chords its options name (^A approve, ^S always, ^R decline, ^X cancel);
// ↑/↓ pick another while the prompt is empty; with the selected one on its row,
// the panel says so instead of offering chords. A request whose provider is gone
// shows why it cannot be answered instead.
Rectangle {
    id: panel
    objectName: "approvals"
    readonly property var approvals: Shell.state.approvals

    visible: approvals.panel
    flexDirection: "column"
    flexShrink: 0
    width: Shell.state.timeline.width
    alignSelf: Shell.state.timeline.align
    border.width: 1
    border.style: "rounded"
    border.color: Theme.colors.error
    paddingX: 1

    Item {
        flexDirection: "row"
        Text {
            objectName: "approvalHeading"
            text: panel.approvals.icon + " Approval required"
            color: Theme.colors.error
        }
        Text {
            objectName: "approvalCount"
            visible: panel.approvals.countText !== ""
            text: "  " + panel.approvals.countText
            color: Theme.colors.dim
        }
    }
    Text {
        objectName: "approvalTitle"
        text: panel.approvals.title
        color: Theme.colors.text
    }
    Repeater {
        model: panel.approvals.items
        delegate: Item {
            objectName: "approval-" + modelData.requestId
            flexDirection: "column"
            Item {
                flexDirection: "row"
                Text {
                    text: modelData.active ? "▸ " : "  "
                    color: modelData.active ? Theme.colors.accent : Theme.colors.dim
                }
                Text {
                    text: modelData.label
                    color: modelData.active ? Theme.colors.text : Theme.colors.dim
                }
            }
            Text {
                objectName: "approvalFailure-" + modelData.requestId
                visible: modelData.failure !== ""
                marginLeft: 2
                wrapMode: "word"
                text: modelData.failure
                color: Theme.colors.error
            }
        }
    }
    Text {
        objectName: "approvalReason"
        visible: panel.approvals.reason !== ""
        wrapMode: "word"
        text: panel.approvals.reason
        color: Theme.colors.dim
    }
    Text {
        objectName: "approvalWhy"
        visible: panel.approvals.why !== ""
        wrapMode: "word"
        text: panel.approvals.why
        color: Theme.colors.warning
    }
    Repeater {
        model: panel.approvals.warnings
        delegate: Text {
            objectName: "approvalWarning-" + modelData.decision
            wrapMode: "word"
            text: modelData.text
            color: Theme.colors.warning
        }
    }
    Text {
        objectName: "approvalHint"
        visible: panel.approvals.hint !== ""
        wrapMode: "word"
        text: panel.approvals.hint
        color: Theme.colors.dim
    }
    Text {
        objectName: "approvalProblem"
        visible: panel.approvals.problem !== ""
        wrapMode: "word"
        text: panel.approvals.problem
        color: Theme.colors.error
    }
}
