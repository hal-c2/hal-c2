import OpenTUI

// The source-control panel: where the branch stands
// (`Shell.state.git`, clipped to the panel by the host) and the actions that
// move it forward. Keys come from the shell's panel-mode
// shortcuts; a commit asks for its message in the prompt's place (Composer).
Rectangle {
    id: panel
    objectName: "sourceControlPanel"
    readonly property var git: Shell.state.git
    readonly property var linked: Shell.state.pullRequests
    readonly property bool focused: Shell.state.layout.rightPanel.focused

    border.width: 1
    border.style: "rounded"
    border.color: focused ? Theme.colors.accent : Theme.colors.faint
    color: Theme.colors.bg
    flexDirection: "column"
    paddingX: 1

    Text {
        objectName: "sourceControlTitle"
        Bold { text: "Source Control"; color: Theme.colors.text }
        Span { text: panel.git.busy ? " · working…" : ""; color: Theme.colors.warning }
    }
    Text {
        text: panel.focused ? "↑/↓ select · Enter activate · Esc back" : Shell.state.keyHints.focusPanel
        color: Theme.colors.dim
    }
    Text {
        visible: !panel.git.available
        text: panel.git.busy ? "  loading git status…" : "  no git status"
        color: Theme.colors.dim
    }
    Item {
        objectName: "gitSummary"
        visible: panel.git.available
        flexDirection: "column"
        Text {
            objectName: "gitBranch"
            text: "on "
            color: Theme.colors.dim
            Span { text: panel.git.branchText; color: Theme.colors.text }
        }
        Text {
            visible: panel.git.syncLine.length > 0
            text: panel.git.syncLine
            color: Theme.colors.dim
        }
        Text {
            objectName: "gitPullRequest"
            // One the thread is linked to has its row below.
            visible: panel.git.prLabel.length > 0
                && !panel.linked.rows.some(row => row.url === panel.git.prUrl)
            Link {
                href: panel.git.prUrl ?? ""
                Span {
                    text: panel.git.prLabel
                    color: panel.git.prState === "open"
                        ? Theme.colors.success
                        : panel.git.prState === "merged" ? Theme.ansi("magenta") : Theme.colors.dim
                }
                Span { text: panel.git.prStateLabel; color: Theme.colors.dim }
            }
        }
        Text { text: panel.git.changesLine; color: Theme.colors.dim }
    }

    Item {
        objectName: "linkedPullRequests"
        visible: panel.linked.rows.length > 0
        flexDirection: "column"
        flexShrink: 0
        Repeater {
            model: panel.linked.rows
            delegate: Text {
                objectName: "linkedPullRequest"
                wrapMode: "none"
                onMouseDown: Shell.dispatch("repo.threadPullRequests", { key: modelData.key })
                Link {
                    href: modelData.url
                    Span {
                        text: modelData.name
                        color: modelData.tone === "open"
                            ? Theme.colors.success
                            : modelData.tone === "merged" ? Theme.ansi("magenta") : Theme.colors.dim
                    }
                }
                Span {
                    text: " " + modelData.state
                    color: modelData.tone === "pending" ? Theme.colors.warning : Theme.colors.dim
                }
                Span { text: " " + modelData.title; color: Theme.colors.text }
            }
        }
        Text {
            visible: panel.linked.more.length > 0
            text: panel.linked.more
            color: Theme.colors.dim
            onMouseDown: Shell.dispatch("repo.threadPullRequests")
        }
    }

    GitActions { marginTop: 1; focused: panel.focused }

    // The running action's stage and how long it has run, as of the server's last report.
    // The stage gives way in a narrow panel; the time is always whole.
    Item {
        objectName: "gitProgress"
        visible: panel.git.progress !== null
        height: 1
        flexShrink: 0
        marginTop: 1
        flexDirection: "row"
        Text {
            flexShrink: 1
            wrapMode: "none"
            text: panel.git.progress ? panel.git.progress.stage : ""
            color: Theme.colors.warning
        }
        Text {
            flexShrink: 0
            text: panel.git.progress ? " " + panel.git.progress.elapsed : ""
            color: Theme.colors.dim
        }
    }

    // The running (or last) action as the server reports it: phases, hooks and
    // their output. A failure stays here until dismissed (x, or a click).
    Item {
        objectName: "gitLog"
        visible: panel.git.log.length > 0
        flexDirection: "column"
        flexShrink: 0
        marginTop: panel.git.progress !== null ? 0 : 1
        onMouseDown: if (panel.git.failed) Shell.dispatch("git.log.dismiss")
        Repeater {
            model: panel.git.log
            delegate: Text {
                // A failure's reason is the part to read: it wraps, the rest stays one row.
                flexShrink: 0
                wrapMode: modelData.kind === "error" ? "word" : "none"
                text: modelData.text
                color: modelData.kind === "error"
                    ? Theme.colors.error
                    : modelData.kind === "phase" ? Theme.colors.text : Theme.colors.dim
            }
        }
        Text {
            visible: panel.git.failed
            text: "x dismiss"
            color: Theme.colors.dim
        }
    }
}
