import OpenTUI

// The agent's question inside the composer, like ComposerPendingUserInputPanel
// (Shell.state.userInput, styled by the host): the header, the question, the
// options around the highlight and the key hint. The typed answer is the
// composer's editor row. Keys live in the host's "userInput" mode; Esc sets
// the question aside and ^U (in the prompt) brings it back. Questions that read right to left
// stand on the right.
Item {
    id: panel
    objectName: "pendingUserInput"
    readonly property var input: Shell.state.userInput

    visible: Shell.state.composer.answering
    flexDirection: "column"
    flexShrink: 0
    marginBottom: 1
    alignItems: input.rtl ? "flex-end" : "stretch"

    Text { text: panel.input.headerLine ?? "" }
    Text { text: panel.input.questionLine ?? ""; color: Theme.colors.text }
    Repeater {
        model: panel.input.options
        delegate: Text { text: modelData.line }
    }
    Repeater {
        model: panel.input.comments
        delegate: Text { text: modelData; color: Theme.colors.dim }
    }
    Repeater {
        model: panel.input.files
        delegate: Item {
            objectName: "answerFile-" + modelData.id
            height: 1
            onMouseDown: modelData.failed ? Shell.dispatch("composer.attachment.retry", { id: modelData.id }) : Shell.dispatch("composer.attachment.remove", { id: modelData.id })
            Text { text: modelData.text; color: modelData.failed ? Theme.colors.warning : Theme.colors.dim }
        }
    }
    Text { text: panel.input.hint ?? ""; color: Theme.colors.dim }
}
