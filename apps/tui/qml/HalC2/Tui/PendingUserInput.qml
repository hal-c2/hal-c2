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
    // Drawn as a message is, so its links open; a press on one is no answer.
    TimelineLine {
        readonly property var drawn: panel.input.drawnQuestion ?? null
        visible: drawn !== null
        width: drawn ? drawn.width : 0
        run: drawn ? TimelineText.runs(drawn.lines, drawn.width)[0] : null
    }
    Repeater {
        model: panel.input.options
        delegate: Text { text: modelData.line }
    }
    Repeater {
        model: panel.input.comments
        delegate: Text { text: modelData; color: Theme.colors.dim }
    }
    // The skills the answer names: a click on one drops it from the text.
    Item {
        visible: (panel.input.skills ?? []).length > 0
        flexDirection: "row"
        height: 1
        overflow: "hidden"
        Repeater {
            model: panel.input.skills
            delegate: Text {
                objectName: "answerSkill-" + modelData.name
                marginRight: 1
                flexShrink: 0
                wrapMode: "none"
                onMouseDown: Shell.dispatch("userInput.skill.remove", { name: modelData.name })
                Span { text: "× "; color: Theme.colors.accent }
                Span { text: modelData.label; color: Theme.colors.text }
            }
        }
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
