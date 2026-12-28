import OpenTUI

// The one open picker from `Shell.state.select`: model,
// effort, access, workspace or branch, or a list another area opened, in a
// rounded accent box above the prompt. ↑/↓, Enter and Esc come from the
// shell's keymap; options are clickable. The host windows and paints the rows.
// A searchable list has a field under its title; typing narrows the options
// (`select.query.set`). An option may carry a longer text (`model.detail`),
// shown under the list while it is highlighted; PgUp/PgDn or the wheel scroll it.
Rectangle {
    id: overlay
    objectName: "selectOverlay"
    readonly property var model: Shell.state.select
    // A new list starts with an empty field (typing breaks a `text` binding).
    readonly property string listTitle: model.title
    onListTitleChanged: search.text = ""

    visible: model.open
    onMouseScroll: (mouse) => {
        const direction = mouse.scroll ? mouse.scroll.direction : ""
        if (direction === "up") Shell.dispatch("select.detail.pageUp")
        else if (direction === "down") Shell.dispatch("select.detail.pageDown")
    }
    border.width: 1
    border.style: "rounded"
    border.color: Theme.colors.accent
    color: Theme.colors.bg
    flexDirection: "column"
    flexShrink: 0
    paddingX: 1

    Text {
        Span { text: overlay.model.title + " ▸ "; color: Theme.colors.accent }
        // The host fits the keys to the row, dropping the least needed first.
        Span { text: overlay.model.hint; color: Theme.colors.dim }
    }

    Item {
        visible: overlay.model.searchable
        flexDirection: "row"
        height: 1
        flexShrink: 0
        Text { flexShrink: 0; text: "⌕ "; color: Theme.colors.accent }
        TextInput {
            id: search
            objectName: "selectSearch"
            flexGrow: 1
            height: 1
            focus: overlay.model.open && overlay.model.searchable
            placeholderText: "Type to search…"
            placeholderColor: Theme.colors.dim
            cursorColor: Theme.colors.accent
            color: Theme.colors.text
            focusedColor: Theme.colors.text
            backgroundColor: Theme.colors.bg
            focusedBackgroundColor: Theme.colors.bg
            onTextEdited: Shell.dispatch("select.query.set", { query: text })
            // The field holds one line, and a file's path can hold more: it is searched whole.
            Keys.onPaste: (event) => {
                const pasted = (event.text || "").replace(/^\s+|\s+$/g, "")
                if (pasted.indexOf("\n") < 0) return
                event.accepted = true
                search.text = pasted.replace(/\n/g, "\u240a")
                Shell.dispatch("select.query.set", { query: pasted })
            }
            // A focused field keeps Enter from the shell's keys, so it applies itself.
            onAccepted: Shell.dispatch("select.confirm")
        }
    }

    Text {
        objectName: "selectStatus"
        visible: overlay.model.rows.length === 0
        text: overlay.model.status === "loading"
            ? "loading…"
            : overlay.model.status === "error" ? "failed to load" : overlay.model.emptyText
        color: overlay.model.status === "error" ? Theme.colors.error : Theme.colors.dim
    }

    Repeater {
        model: overlay.model.rows
        delegate: Rectangle {
            flexDirection: "column"
            flexShrink: 0
            color: modelData.active ? Theme.colors.selectedBg : Theme.colors.bg
            onMouseDown: Shell.dispatch("select.choose", { index: modelData.index })
            Text { height: 1; wrapMode: "none"; text: modelData.name }
            Text {
                visible: modelData.description !== null
                height: 1
                wrapMode: "none"
                text: modelData.description !== null ? modelData.description : ""
            }
        }
    }

    Repeater {
        model: overlay.model.detail
        delegate: Text { height: 1; flexShrink: 0; wrapMode: "none"; text: modelData; color: Theme.colors.text }
    }
    Text {
        visible: overlay.model.detailMore !== ""
        height: 1
        flexShrink: 0
        wrapMode: "none"
        text: overlay.model.detailMore
        color: Theme.colors.dim
    }
}
