import OpenTUI

// The prompt: a rounded faint box as wide
// as `composer.surfaceWidth`, centred in the conversation column, holding the
// agent's question, the attachment chips, the editor row and the footer; the
// checkout context (`composer.context`) sits under it. The editor row is the
// editor while the prompt has the keys (`composer.inputFocused`), the answer
// field while a question is open, and otherwise a caption
// (`composer.caption`: "^P prompt · …"). Enter sends (`composer.submit`),
// Shift+Enter adds a line; a paste that is an image (bytes or a path) becomes
// an attachment (`composer.paste` returns true and the text is not inserted).
// The editor is as tall as the host's layout says (`layout.editorRows`).
// Renaming a thread, writing a commit message or pasting a cluster invite
// swaps the box for a one-line prompt in the accent colour (the rename and
// commit modes).
Item {
    id: dock
    objectName: "composerDock"
    readonly property var model: Shell.state.composer
    readonly property var question: Shell.state.userInput
    readonly property bool showEditor: model.inputFocused && !model.answering
    readonly property bool showAnswer: model.inputFocused && model.answering && question.typedAnswer !== false
    property alias input: promptInput
    property alias answer: answerInput
    property alias footer: footerView
    // How plugins' "composer.actions" contributions sit next to the built-in controls.
    property alias actionsMode: footerView.actionsMode
    // "rename", "commit", "join" or "" (the prompt itself).
    readonly property string auxMode: Shell.state.mode === "rename" && Shell.state.overlay !== null
        ? "rename"
        : Shell.state.mode === "commit" && Shell.state.git.commitPrompt !== null ? "commit"
        : Shell.state.mode === "join" && Shell.state.cluster.joining ? "join"
        : Shell.state.mode === "ask" && Shell.state.ask !== null ? "ask" : ""
    // What the box is asking for: the mode's name, or the host's question (`ask.label`).
    readonly property string auxLabel: auxMode === "ask" ? Shell.state.ask.label : auxMode
    // Prefill the title each time a rename opens (typing breaks a `text` binding).
    onAuxModeChanged: {
        if (auxMode === "rename") renameInput.text = Shell.state.overlay.title
        if (auxMode === "join") joinInput.text = ""
    }
    // Each commit prompt starts with an empty message, or the one a failed commit was
    // given, and keeps it while its file picker is open.
    readonly property int commitSeq: Shell.state.git.commitPrompt !== null ? Shell.state.git.commitPrompt.seq : 0
    onCommitSeqChanged: commitInput.text = Shell.state.git.commitPrompt !== null ? Shell.state.git.commitPrompt.message : ""
    // One question can follow another without the mode changing.
    readonly property int askSeq: Shell.state.ask !== null ? Shell.state.ask.seq : 0
    onAskSeqChanged: if (Shell.state.ask !== null) askInput.text = Shell.state.ask.value

    width: model.surfaceWidth
    alignSelf: "center"
    flexDirection: "column"
    flexShrink: 0

    Rectangle {
        objectName: "composerAux"
        visible: dock.auxMode !== ""
        border.width: 1
        border.style: "rounded"
        border.color: Theme.colors.accent
        color: Theme.colors.bg
        flexDirection: "column"
        flexShrink: 0
        paddingX: 1

        Item {
            flexDirection: "row"
            height: 1
            Text {
                flexShrink: 0
                text: dock.auxLabel + " ▸ "
                color: Theme.colors.accent
            }
            TextInput {
                id: askInput
                objectName: "askInput"
                visible: dock.auxMode === "ask"
                flexGrow: 1
                height: 1
                focus: dock.auxMode === "ask"
                masked: Shell.state.ask !== null && Shell.state.ask.secret === true
                placeholderText: Shell.state.ask !== null ? Shell.state.ask.placeholder : ""
                placeholderColor: Theme.colors.dim
                cursorColor: Theme.colors.accent
                color: Theme.colors.text
                focusedColor: Theme.colors.text
                backgroundColor: Theme.colors.bg
                focusedBackgroundColor: Theme.colors.bg
                onTextEdited: Shell.dispatch("ask.edited")
                onAccepted: Shell.dispatch("ask.submit", { text: text })
            }
            TextInput {
                id: renameInput
                objectName: "renameInput"
                visible: dock.auxMode === "rename"
                flexGrow: 1
                height: 1
                focus: dock.auxMode === "rename"
                placeholderText: "New thread title…"
                placeholderColor: Theme.colors.dim
                cursorColor: Theme.colors.accent
                color: Theme.colors.text
                focusedColor: Theme.colors.text
                backgroundColor: Theme.colors.bg
                focusedBackgroundColor: Theme.colors.bg
                onAccepted: Shell.dispatch("thread.rename", { key: Shell.state.overlay.threadKey, title: text })
            }
            TextInput {
                id: commitInput
                objectName: "commitMessage"
                visible: dock.auxMode === "commit"
                flexGrow: 1
                height: 1
                focus: dock.auxMode === "commit"
                placeholderText: "Commit message…"
                placeholderColor: Theme.colors.dim
                cursorColor: Theme.colors.accent
                color: Theme.colors.text
                focusedColor: Theme.colors.text
                backgroundColor: Theme.colors.bg
                focusedBackgroundColor: Theme.colors.bg
                onAccepted: Shell.dispatch("git.commit", { message: text })
            }
            TextInput {
                id: joinInput
                objectName: "clusterJoinLink"
                visible: dock.auxMode === "join"
                flexGrow: 1
                height: 1
                focus: dock.auxMode === "join"
                placeholderText: "Invite link from the other machine…"
                placeholderColor: Theme.colors.dim
                cursorColor: Theme.colors.accent
                color: Theme.colors.text
                focusedColor: Theme.colors.text
                backgroundColor: Theme.colors.bg
                focusedBackgroundColor: Theme.colors.bg
                onAccepted: Shell.dispatch("cluster.join", { link: text })
            }
        }
        Text {
            text: dock.auxMode === "commit" ? Shell.state.git.commitPrompt.hint
                : (dock.auxMode === "ask" ? "Enter accept" : "Enter " + dock.auxMode) + " · Esc cancel"
            color: Theme.colors.dim
        }
    }

    Rectangle {
        id: frame
        objectName: "composer"
        visible: dock.auxMode === ""
        border.width: 1
        border.style: "rounded"
        border.color: Theme.colors.faint
        color: Theme.colors.bg
        flexDirection: "column"
        flexShrink: 0
        paddingX: 1

        PendingUserInput {}

        // The provider cannot run a turn (signed out, disabled): what to do about it.
        Item {
            objectName: "composerNotice"
            visible: dock.model.notice !== null
            flexDirection: "column"
            flexShrink: 0
            Repeater {
                model: dock.model.noticeLines
                delegate: Text {
                    height: 1
                    flexShrink: 0
                    wrapMode: "none"
                    text: (index === 0 ? "⚠ " : "  ") + modelData
                    color: Theme.colors.warning
                }
            }
        }

        // A subagent waits on the user: its question is answered here, an approval in its thread.
        Item {
            objectName: "composerChildRequest"
            visible: dock.model.childRequest !== null
            flexDirection: "row"
            height: 1
            flexShrink: 0
            Text {
                flexShrink: 0
                wrapMode: "none"
                text: dock.model.childRequest ? "⚠ " + dock.model.childRequest.text + " " : ""
                color: Theme.colors.warning
            }
            Text {
                objectName: "composerChildRequestOpen"
                flexShrink: 0
                wrapMode: "none"
                text: dock.model.childRequest ? "[" + dock.model.childRequest.open + "]" : ""
                color: Theme.colors.accent
                onMouseDown: Shell.dispatch(dock.model.childRequest.action, dock.model.childRequest.payload)
            }
        }

        // The new thread starts on the fallback model: why, and the way back to the default
        // (palette commands too).
        Item {
            objectName: "composerFallback"
            readonly property var fallback: dock.model.fallback
            visible: fallback !== null
            flexDirection: "column"
            flexShrink: 0
            Repeater {
                model: dock.model.fallback ? dock.model.fallback.lines : []
                delegate: Text {
                    height: 1
                    flexShrink: 0
                    wrapMode: "none"
                    text: (index === 0 ? "⚠ " : "  ") + modelData
                    color: Theme.colors.warning
                }
            }
            Item {
                flexDirection: "row"
                height: 1
                flexShrink: 0
                Text {
                    flexShrink: 0
                    wrapMode: "none"
                    text: !dock.model.fallback ? "" : dock.model.fallback.lastLine === "" ? "  " : (dock.model.fallback.lines.length === 0 ? "⚠ " : "  ") + dock.model.fallback.lastLine + " "
                    color: Theme.colors.warning
                }
                Text {
                    objectName: "composerFallbackUse"
                    flexShrink: 0
                    wrapMode: "none"
                    text: dock.model.fallback ? "[" + dock.model.fallback.use + "]" : ""
                    color: Theme.colors.accent
                    onMouseDown: Shell.dispatch("composer.fallback.useDefault")
                }
                Text {
                    objectName: "composerFallbackDismiss"
                    flexShrink: 0
                    text: " ×"
                    color: Theme.colors.dim
                    onMouseDown: Shell.dispatch("composer.fallback.dismiss")
                }
            }
        }

        // What "/usage-limits" answered: the provider's windows, until the next message is sent.
        Item {
            objectName: "composerLimits"
            visible: dock.model.limitLines.length > 0
            flexDirection: "column"
            flexShrink: 0
            Repeater {
                model: dock.model.limitLines
                delegate: Text {
                    height: 1
                    flexShrink: 0
                    wrapMode: "none"
                    text: modelData
                    color: Theme.colors.dim
                }
            }
        }

        // "/clear" was sent: the next message starts over, unless this is dismissed.
        Item {
            objectName: "composerFresh"
            visible: dock.model.freshNotice !== null
            flexDirection: "row"
            height: 1
            flexShrink: 0
            Text {
                flexShrink: 0
                wrapMode: "none"
                text: dock.model.freshNotice || ""
                color: Theme.colors.accent
            }
            Text {
                objectName: "composerFreshDismiss"
                flexShrink: 0
                text: " ×"
                color: Theme.colors.dim
                onMouseDown: Shell.dispatch("composer.fresh.dismiss")
            }
        }

        // Files and models referenced with "@": a click on a chip drops it and its mention.
        Item {
            objectName: "composerReferences"
            visible: dock.model.references.length + dock.model.models.length + dock.model.contexts.length + dock.model.citations.length > 0
            flexDirection: "row"
            height: 1
            flexShrink: 0
            overflow: "hidden"
            Repeater {
                model: dock.model.references
                delegate: Text {
                    objectName: "composerReference-" + modelData.path
                    marginRight: 1
                    flexShrink: 0
                    wrapMode: "none"
                    onMouseDown: Shell.dispatch("composer.reference.remove", { path: modelData.path })
                    Span { text: "× "; color: Theme.colors.accent }
                    Span { text: modelData.label; color: Theme.colors.text }
                }
            }
            Repeater {
                model: dock.model.models
                delegate: Text {
                    objectName: "composerNamedModel-" + modelData.token
                    marginRight: 1
                    flexShrink: 0
                    wrapMode: "none"
                    onMouseDown: Shell.dispatch("composer.reference.remove", { token: modelData.token })
                    Span { text: "× "; color: Theme.colors.accent }
                    Span { text: modelData.label; color: Theme.colors.text }
                }
            }
            // Quoted parts of earlier replies: the cross removes one, the words comment on it.
            Repeater {
                model: dock.model.citations
                delegate: Item {
                    objectName: "composerCitation-" + modelData.id
                    flexDirection: "row"
                    marginRight: 1
                    flexShrink: 0
                    height: 1
                    Text {
                        objectName: "composerCitationRemove-" + modelData.id
                        wrapMode: "none"
                        text: "× "
                        color: Theme.colors.accent
                        onMouseDown: Shell.dispatch("composer.citation.remove", { id: modelData.id })
                    }
                    Text {
                        objectName: "composerCitationLabel-" + modelData.id
                        wrapMode: "none"
                        text: modelData.label
                        color: Theme.colors.text
                        onMouseDown: Shell.dispatch("citation.comment", { id: modelData.id })
                    }
                }
            }
            // Terminal output and diff notes picked as context: sent with the reply.
            Repeater {
                model: dock.model.contexts
                delegate: Text {
                    objectName: "composerContext-" + modelData.id
                    marginRight: 1
                    flexShrink: 0
                    wrapMode: "none"
                    onMouseDown: Shell.dispatch("composer.context.remove", { id: modelData.id })
                    Span { text: "× "; color: Theme.colors.accent }
                    Span { text: modelData.label; color: Theme.colors.text }
                }
            }
        }

        Item {
            objectName: "composerAttachments"
            visible: dock.model.attachments.length > 0
            flexDirection: "row"
            flexShrink: 0
            Repeater {
                model: dock.model.visibleAttachments
                delegate: Item {
                    objectName: "composerAttachment-" + modelData.name
                    width: 14
                    marginRight: 1
                    flexDirection: "column"
                    onMouseDown: modelData.failed ? Shell.dispatch("composer.attachment.retry", { id: modelData.id }) : Shell.dispatch("composer.attachment.remove", { id: modelData.id })
                    Item {
                        flexDirection: "row"
                        height: 1
                        Text { text: modelData.failed ? "↻ " : "× "; color: modelData.failed ? Theme.colors.warning : Theme.colors.accent }
                        Text { text: modelData.label; color: Theme.colors.text }
                    }
                    Image {
                        visible: modelData.image !== null
                        width: 8
                        height: 3
                        fit: "fill"
                        protocol: Shell.state.graphics.protocol
                        source: modelData.image ? modelData.image.source : null
                    }
                }
            }
            Text {
                visible: dock.model.moreAttachments !== ""
                text: dock.model.moreAttachments
                color: Theme.colors.dim
                // Squeezed by the chips on a narrow composer, as in the OpenTUI client.
                flexShrink: 1
            }
        }

        Item {
            objectName: "composerEditorRow"
            flexDirection: "row"
            height: dock.model.answering ? 1 : Shell.state.layout.editorRows
            flexShrink: 0
            overflow: "hidden"
            onMouseDown: Shell.dispatch("composer.focus")

            TextArea {
                id: promptInput
                objectName: "composerInput"
                visible: dock.showEditor
                // The focus binding can land before the editor is shown again (a
                // hidden renderable drops focus), so take it once it is visible.
                onVisibleChanged: if (visible && dock.showEditor) forceActiveFocus()
                flexGrow: 1
                height: Shell.state.layout.editorRows
                focus: dock.showEditor
                placeholderText: dock.model.placeholder
                placeholderColor: Theme.colors.dim
                wrapMode: "word"
                // Plain Enter is taken by Keys.onPressed (send), ↑/↓ recall earlier prompts
                // when the prompt is empty; Shift+Enter and Ctrl+J add a line.
                keyBindings: [
                    { name: "return", shift: true, action: "newline" },
                    { name: "kpenter", shift: true, action: "newline" },
                    { name: "linefeed", action: "newline" },
                    { name: "z", ctrl: true, action: "undo" },
                    { name: "_", ctrl: true, action: "undo" }
                ]
                color: Theme.colors.text
                focusedColor: Theme.colors.text
                backgroundColor: Theme.colors.bg
                focusedBackgroundColor: Theme.colors.bg
                // Typing breaks a `text` binding; follow the host's draft by hand
                // (sent, cleared, restored from the editor).
                document: dock.model.target
                readonly property string hostText: dock.model.text
                onHostTextChanged: if (text !== hostText) text = hostText
                onTextEdited: Shell.dispatch("composer.text.set", { text: text })
                Keys.onPressed: (event) => {
                    if (event.key === "return" && !event.shift && !event.ctrl && !event.alt) {
                        Shell.dispatch("composer.submit")
                        event.accepted = true
                    } else if (event.key === "return" || event.key === "kpenter" || event.key === "linefeed") {
                        // An empty list item moves out of its list instead of starting a line.
                        event.accepted = Shell.dispatch("composer.list.newLine") === true
                    } else if ((event.key === "up" || event.key === "down") && !event.shift && !event.ctrl && !event.alt) {
                        // Recall earlier prompts; the host declines when there is nothing to recall.
                        event.accepted = Shell.dispatch(event.key === "up" ? "composer.history.previous" : "composer.history.next") === true
                    }
                }
                Keys.onPaste: (event) => {
                    const mimeType = event.metadata && event.metadata.mimeType ? event.metadata.mimeType : ""
                    event.accepted = Shell.dispatch("composer.paste", { text: event.text, bytes: event.bytes, mimeType: mimeType }) === true
                }
            }
            // A typed answer; it wins over the options.
            TextInput {
                id: answerInput
                objectName: "userInputAnswer"
                visible: dock.showAnswer
                onVisibleChanged: if (visible && focus === false && Shell.state.mode === "userInput") forceActiveFocus()
                flexGrow: 1
                height: 1
                focus: dock.showAnswer && Shell.state.mode === "userInput"
                // Undo brings back erased text: Ctrl+Z, or Ctrl+_ as most terminals send
                // the field's own Ctrl+-.
                keyBindings: [
                    { name: "z", ctrl: true, action: "undo" },
                    { name: "_", ctrl: true, action: "undo" },
                    // Setting bindings drops the one-line field's own Enter.
                    { name: "return", action: "submit" },
                    { name: "kpenter", action: "submit" },
                    { name: "linefeed", action: "submit" }
                ]
                masked: dock.question.secret === true
                document: dock.question.document ?? ""
                placeholderText: dock.question.answerPlaceholder ?? ""
                placeholderColor: Theme.colors.dim
                color: Theme.colors.text
                focusedColor: Theme.colors.text
                backgroundColor: Theme.colors.bg
                focusedBackgroundColor: Theme.colors.bg
                // Typing breaks a `text` binding, so follow the host's answer by hand.
                readonly property string hostText: dock.question.pending ? dock.question.customAnswer : ""
                onHostTextChanged: if (text !== hostText) text = hostText
                onTextEdited: Shell.dispatch("userInput.answer.set", { text: text })
                // A focused field keeps Enter from window shortcuts, so it submits itself.
                onAccepted: Shell.dispatch("userInput.submit")
                // The field gets Space before the window's shortcut: while nothing is typed it ticks.
                Keys.onPressed: (event) => {
                    if (event.key === "space") event.accepted = Shell.dispatch("userInput.toggle") === true
                }
                // The field drops line breaks, which would change a secret unseen.
                Keys.onPaste: (event) => {
                    if (masked) event.accepted = Shell.dispatch("userInput.secret.paste", { text: event.text }) === true
                }
            }
            Text {
                objectName: "composerCaption"
                visible: !dock.showEditor && !dock.showAnswer
                flexGrow: 1
                text: dock.model.caption
            }
        }

        ComposerFooter { id: footerView; objectName: "composerFooter" }
    }

    Item {
        objectName: "composerContext"
        visible: dock.model.context !== null
        flexDirection: "row"
        flexShrink: 0
        paddingX: 1
        Text {
            objectName: "composerWorkspace"
            flexShrink: 0
            text: dock.model.context ? dock.model.context.workspace : ""
            color: Theme.colors.dim
            onMouseDown: if (dock.model.context && dock.model.context.pickable) Shell.dispatch("composer.workspacePicker.toggle")
        }
        Item { flexGrow: 1 }
        Text {
            objectName: "composerBranch"
            flexShrink: 0
            text: dock.model.context ? dock.model.context.branch : ""
            color: Theme.colors.dim
            onMouseDown: if (dock.model.context && dock.model.context.pickable) Shell.dispatch("composer.branchPicker.toggle")
        }
    }
}
