import OpenTUI

// Pending approvals (Shell.state.approvals) with no call on a loaded row to be
// answered on, under the timeline at its width.
// The selected one says what kind of permission it wants and answers to the
// chords its options name (^A approve, ^S always, ^R decline, ^X cancel);
// ↑/↓ pick another while the prompt is empty; with the selected one on its row,
// the panel says so instead of offering chords. A request whose provider is gone
// shows why it cannot be answered instead.
// The host fits it to the rows the pane has (`approvalPanel.ts`, `approvals.form`) and approves
// only what that shows, so this draws the form as it is.
Rectangle {
    id: panel
    objectName: "approvals"
    // Over the row the timeline draws even when it is left none.
    color: Theme.colors.bg
    readonly property var form: Shell.state.approvals.form

    visible: form !== null && form.rows > 0
    flexDirection: "column"
    flexShrink: 0
    width: Shell.state.timeline.width
    alignSelf: Shell.state.timeline.align

    Component {
        id: partText
        // The type that says what it drew of an approval (`drawnAsks.ts`).
        TimelineText {
            objectName: modelData.name
            ask: modelData.ask
            height: modelData.rows
            flexShrink: 0
            wrapMode: "none"
            text: modelData.text
        }
    }
    // A Rectangle's border is on once it has a style, so the form without one is another item.
    Rectangle {
        visible: panel.form !== null && panel.form.border
        flexDirection: "column"
        flexShrink: 0
        color: Theme.colors.bg
        border.width: 1
        border.style: "rounded"
        border.color: Theme.colors.error
        paddingX: 1
        Repeater {
            model: panel.form !== null && panel.form.border ? panel.form.parts : []
            delegate: partText
        }
    }
    Item {
        visible: panel.form !== null && !panel.form.border
        flexDirection: "column"
        flexShrink: 0
        paddingX: 1
        Repeater {
            model: panel.form !== null && !panel.form.border ? panel.form.parts : []
            delegate: partText
        }
    }
}
