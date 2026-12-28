import OpenTUI

// The field that finds text in the open thread, under its header, with the
// match it is at (`Shell.state.threadFind`, `threadFind.ts`). The timeline
// draws the match itself.
Item {
    id: bar
    objectName: "findBar"
    readonly property var find: Shell.state.threadFind
    readonly property string error: find !== null ? find.error : ""

    // Each opening starts with an empty field.
    readonly property int seq: find !== null ? find.seq : 0
    onSeqChanged: field.text = ""

    height: 1
    flexDirection: "row"
    flexShrink: 0

    TextInput {
        id: field
        objectName: "findField"
        height: 1
        flexGrow: 1
        focus: Shell.state.mode === "find"
        placeholderText: bar.find !== null ? bar.find.hint : ""
        placeholderColor: Theme.colors.dim
        color: Theme.colors.text
        focusedColor: Theme.colors.text
        cursorColor: Theme.colors.accent
        backgroundColor: Theme.colors.bg
        focusedBackgroundColor: Theme.colors.bg
        // Enter, the number pad's too, is a field's own key, before any keymap's.
        Keys.onPressed: (event) => {
            if (!["return", "kpenter"].includes(event.key) || event.ctrl || event.alt) return
            Shell.dispatch(event.shift ? "thread.find.previous" : "thread.find.next")
            event.accepted = true
        }
        onTextEdited: Shell.dispatch("thread.find.type", { text: text })
    }
    Text {
        objectName: "findCount"
        flexShrink: 0
        wrapMode: "none"
        text: bar.find === null ? "" : bar.error !== "" ? " " + bar.error : " " + bar.find.count
        color: bar.error !== "" ? Theme.colors.error : Theme.colors.dim
    }
}
