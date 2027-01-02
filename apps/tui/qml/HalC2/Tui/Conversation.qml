import OpenTUI

// The main column's conversation. The thread sits in a
// rounded faint pane: the header, the context meter, the timeline and the
// pending approvals. The file browser, the Spaces, the diff viewer and the
// image preview take the pane's place while open, in that order; the revert
// picker follows. A new-thread draft shows the pane empty (the composer below
// holds the draft).
Rectangle {
    id: conversation
    objectName: "conversation"
    readonly property var page: Shell.state.page
    readonly property var timeline: Shell.state.timeline
    readonly property var header: draft ? null : timeline.header
    readonly property bool draft: page.kind === "draft"
    readonly property bool filesOpen: Shell.state.files.open
    readonly property bool spaceOpen: !filesOpen && Shell.state.space.open
    readonly property bool diffOpen: !filesOpen && !spaceOpen && Shell.state.diff.open
    readonly property bool imageOpen: !filesOpen && !spaceOpen && !diffOpen && Shell.state.imageViewer !== null

    color: Theme.colors.bg
    flexDirection: "column"

    Notifications {}
    UpdateNotice {}

    Rectangle {
        id: pane
        objectName: "conversationPane"
        // What a short terminal has no room for is cut inside the border, not drawn over it.
        overflow: "hidden"
        // The rows from the top of the timeline down that no other panel under it takes.
        readonly property int spareRows: layoutHeight - 1 - timelineView.y
            - (scrollToEnd.visible ? 1 : 0)
            - (planView.visible ? planView.layoutHeight : 0)
            - (approvalsView.visible ? approvalsView.layoutHeight : 0)
        visible: !conversation.filesOpen && !conversation.spaceOpen && !conversation.diffOpen && !conversation.imageOpen
        flexDirection: "column"
        flexGrow: 1
        flexShrink: 1
        border.width: 1
        border.style: "rounded"
        border.color: Theme.colors.faint
        paddingX: 1

        Text {
            objectName: "conversationEmpty"
            visible: conversation.timeline.kind === "none" && !conversation.draft
            text: conversation.timeline.emptyHint
            color: Theme.colors.dim
        }
        Item {
            visible: conversation.header !== null
            flexDirection: "row"
            flexShrink: 0
            Text {
                objectName: "conversationTitle"
                flexGrow: 1
                flexShrink: 1
                text: conversation.header ? conversation.header.text : ""
                onMouseDown: (mouse) => {
                    mouse.accepted = true
                    Shell.dispatch("thread.title.menu", { x: mouse.screenX, y: mouse.screenY })
                }
            }
            Text {
                objectName: "conversationStatus"
                text: conversation.header ? conversation.header.right.text : ""
            }
        }
        Text {
            objectName: "sideChatBar"
            visible: conversation.header !== null && Shell.state.sideChat !== null && Shell.state.sideChat.bar !== null
            height: 1
            flexShrink: 0
            wrapMode: "none"
            truncate: true
            text: Shell.state.sideChat ? Shell.state.sideChat.bar ?? "" : ""
            color: Theme.colors.accent
            onMouseDown: Shell.dispatch("sideChat.switch")
        }
        HeavyUse { visible: conversation.header !== null && use !== null }
        FindBar { visible: conversation.header !== null && find !== null }
        // The header of a plugin's thread, built by the host (`Shell.state.pluginExtras`).
        Item {
            objectName: "pluginHeader"
            flexDirection: "column"
            flexShrink: 0
        }
        // A planner thread's run, which the terminal draws itself (`Shell.state.plannerHeader`).
        Item {
            objectName: "plannerHeader"
            visible: Shell.state.plannerHeader !== null
            flexDirection: "column"
            flexShrink: 0
            Item {
                flexDirection: "row"
                flexShrink: 0
                Text {
                    objectName: "plannerHeaderTitle"
                    flexGrow: 1
                    flexShrink: 1
                    text: Shell.state.plannerHeader ? Shell.state.plannerHeader.title : ""
                    font.bold: true
                }
                Text {
                    objectName: "plannerHeaderTask"
                    visible: Shell.state.plannerHeader !== null && Shell.state.plannerHeader.task !== ""
                    text: Shell.state.plannerHeader ? "  " + Shell.state.plannerHeader.task : ""
                    color: Theme.colors.dim
                }
                Text {
                    objectName: "plannerHeaderApply"
                    visible: Shell.state.plannerHeader !== null && Shell.state.plannerHeader.apply !== ""
                    text: Shell.state.plannerHeader ? "  [" + Shell.state.plannerHeader.apply + "]" : ""
                    color: Theme.colors.accent
                    onMouseDown: Qt.callLater(Shell.dispatch, "planner.applyRun")
                }
            }
            Text {
                objectName: "plannerHeaderStatus"
                text: Shell.state.plannerHeader ? Shell.state.plannerHeader.status : ""
                color: Theme.colors.dim
            }
            Text {
                objectName: "plannerHeaderProblem"
                visible: Shell.state.plannerHeader !== null && Shell.state.plannerHeader.problem !== ""
                text: Shell.state.plannerHeader ? Shell.state.plannerHeader.problem : ""
                color: Theme.colors.error
                wrapMode: "word"
            }
        }
        // A code review's thread: the pull request, verdict and where the review is, which the
        // terminal draws itself (`Shell.state.reviewHeader`).
        Item {
            objectName: "reviewHeader"
            visible: Shell.state.reviewHeader !== null
            flexDirection: "column"
            flexShrink: 0
            Item {
                flexDirection: "row"
                flexShrink: 0
                Text {
                    objectName: "reviewHeaderTitle"
                    flexGrow: 1
                    flexShrink: 1
                    text: Shell.state.reviewHeader ? Shell.state.reviewHeader.title : ""
                    font.bold: true
                }
                Text {
                    objectName: "reviewHeaderVerdict"
                    visible: Shell.state.reviewHeader !== null && Shell.state.reviewHeader.verdict !== ""
                    text: Shell.state.reviewHeader ? "  " + Shell.state.reviewHeader.verdict : ""
                    color: Theme.colors.dim
                }
                Text {
                    objectName: "reviewHeaderPublish"
                    visible: Shell.state.reviewHeader !== null && Shell.state.reviewHeader.publish !== ""
                    text: Shell.state.reviewHeader ? "  [" + Shell.state.reviewHeader.publish + "]" : ""
                    color: Theme.colors.accent
                    onMouseDown: Qt.callLater(Shell.dispatch, "review.publish")
                }
                Text {
                    objectName: "reviewHeaderStop"
                    visible: Shell.state.reviewHeader !== null && Shell.state.reviewHeader.stop !== ""
                    text: Shell.state.reviewHeader ? "  [" + Shell.state.reviewHeader.stop + "]" : ""
                    color: Theme.colors.accent
                    onMouseDown: Qt.callLater(Shell.dispatch, "review.stop")
                }
            }
            Text {
                objectName: "reviewHeaderStatus"
                text: Shell.state.reviewHeader ? Shell.state.reviewHeader.status : ""
                color: Theme.colors.dim
            }
            Text {
                objectName: "reviewHeaderProblem"
                visible: Shell.state.reviewHeader !== null && Shell.state.reviewHeader.problem !== ""
                text: Shell.state.reviewHeader ? Shell.state.reviewHeader.problem : ""
                color: Theme.colors.error
                wrapMode: "word"
            }
        }
        Text {
            objectName: "pluginHeaderProblem"
            visible: Shell.state.pluginExtras.header !== null
            flexShrink: 0
            text: Shell.state.pluginExtras.header ?? ""
            color: Theme.colors.error
            wrapMode: "word"
        }
        Text {
            objectName: "contextWindow"
            visible: conversation.timeline.context !== null && !conversation.draft
            text: conversation.timeline.context ?? ""
        }
        Timeline {
            id: timelineView
            visible: conversation.timeline.kind !== "none" && !conversation.draft
        }
        Text {
            id: scrollToEnd
            objectName: "scrollToEnd"
            visible: timelineView.visible && timelineView.awayFromEnd
            flexShrink: 0
            text: "[ ▾ Scroll to end" + Shell.state.keyHints.scrollEnd + " ]"
            color: Theme.colors.accent
            onMouseDown: Qt.callLater(Shell.dispatch, "timeline.showEnd")
        }
        PlanStatus { id: planView; visible: !conversation.draft && Shell.state.planStatus !== null }
        Approvals { id: approvalsView; visible: !conversation.draft && Shell.state.approvals.panel }
        ExtensionStatus {
            visible: !conversation.draft && whole > 0
            // The conversation keeps a row of its own where there are two.
            room: pane.spareRows > 1 ? pane.spareRows - 1 : pane.spareRows
        }
    }
    FilesPanel {}
    FileViewer {}
    SpaceView { visible: conversation.spaceOpen }
    DiffViewer { visible: conversation.diffOpen; flexShrink: 1 }
    ImageViewer { visible: conversation.imageOpen }
}
