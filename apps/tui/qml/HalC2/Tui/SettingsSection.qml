import OpenTUI

// A settings page the terminal can change (`Shell.state.settingsSection`:
// scheduled tasks, diagnostics, storage, …) in the conversation's place. The
// host paints the rows that fit and marks the selected one; ↑/↓ move, Enter
// runs the row, Esc goes back (the `section` keymap). A row that takes text
// opens the one-line field under the rows (`input`; Enter saves, Esc cancels),
// and a step that must be confirmed shows its question there (`confirm`; y / n).
Rectangle {
    id: page
    objectName: "settingsSection"
    readonly property var section: Shell.state.settingsSection
    readonly property var input: section.input
    readonly property var confirm: section.confirm
    // Typing breaks a `text` binding, so the field is filled each time it opens, and
    // emptied when it closes: what was typed may be a secret.
    readonly property int inputSeq: input ? input.seq : 0
    onInputSeqChanged: field.text = input ? input.value : ""

    border.width: 1
    border.style: "rounded"
    border.color: Theme.colors.accent
    color: Theme.colors.bg
    flexDirection: "column"
    paddingX: 1
    // Heard here, so a drag that leaves the rows it started on is still followed.
    onMouseDrag: (mouse) => Shell.dispatch("section.drag", { x: mouse.screenX })
    onMouseUp: (mouse) => Shell.dispatch("section.release", { x: mouse.screenX })

    Text {
        objectName: "settingsSectionHeader"
        flexShrink: 0
        wrapMode: "none"
        truncate: true
        text: page.section.title
        color: Theme.colors.accent
        Span { text: "  ·  " + page.section.hint; color: Theme.colors.dim }
    }
    Item {
        flexDirection: "column"
        flexShrink: 0
        Repeater {
            model: page.section.rows
            delegate: Rectangle {
                flexShrink: 0
                height: 1
                color: modelData.selected ? Theme.colors.selectedBg : Theme.colors.bg
                onMouseDown: if (modelData.selectable) Shell.dispatch("section.activate", { id: modelData.id })
                Text {
                    wrapMode: "none"
                    truncate: true
                    text: modelData.line
                }
            }
        }
        // Where rows can be dragged, this takes the mouse for them: a redraw replaces
        // every row, and a drag must keep the thing that heard its press.
        Rectangle {
            objectName: "settingsSectionDrag"
            z: 1
            visible: page.section.draggable
            position: "absolute"
            top: 0
            left: 0
            width: "100%"
            height: "100%"
            color: "transparent"
            onMouseDown: (mouse) => Shell.dispatch("section.press", {
                line: mouse.y, column: mouse.x, x: mouse.screenX, button: mouse.button
            })
        }
    }
    Item { flexGrow: 1; flexShrink: 1 }
    Item {
        objectName: "settingsSectionConfirm"
        visible: page.confirm !== null
        flexDirection: "column"
        flexShrink: 0
        Repeater {
            model: page.confirm ? page.confirm.lines : []
            delegate: Text { height: 1; wrapMode: "none"; text: modelData; color: Theme.colors.warning }
        }
        Text { text: page.confirm ? page.confirm.hint : ""; color: Theme.colors.dim }
    }
    Item {
        objectName: "settingsSectionInput"
        visible: page.input !== null
        flexDirection: "column"
        flexShrink: 0
        Item {
            flexDirection: "row"
            height: 1
            Text {
                flexShrink: 0
                text: (page.input ? page.input.label : "") + " ▸ "
                color: Theme.colors.accent
            }
            TextInput {
                id: field
                objectName: "settingsSectionField"
                flexGrow: 1
                height: 1
                focus: page.input !== null
                onVisibleChanged: if (visible && page.input !== null) forceActiveFocus()
                masked: page.input !== null && page.input.secret === true
                placeholderText: page.input ? page.input.placeholder : ""
                placeholderColor: Theme.colors.dim
                cursorColor: Theme.colors.accent
                color: Theme.colors.text
                focusedColor: Theme.colors.text
                backgroundColor: Theme.colors.bg
                focusedBackgroundColor: Theme.colors.bg
                onAccepted: Shell.dispatch("section.input.submit", { text: text })
            }
        }
        Text { text: "Enter save · Esc cancel"; color: Theme.colors.dim }
    }
}
