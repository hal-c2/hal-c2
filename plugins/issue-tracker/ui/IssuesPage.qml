pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// The Issues page: the open GitHub issues of the repositories the tracker
// follows, and what its triage agents propose for them. From an issue, an
// agent drafts a follow-up question or a summary, or starts implementing it in
// a thread of its own. Nothing an agent proposes reaches GitHub until it is
// applied here. Follows the `tracker` topic of each MC that runs the tracker,
// one MC at a time.
Item {
    id: page

    property var plugin
    // environment → the last value of its `tracker` topic.
    property var byEnvironment: ({})
    // environment → its watch.
    property var watches: ({})
    property string environment: ""
    readonly property var tracker: byEnvironment[environment] ?? null
    // "" follows every repository in the list.
    property string repository: ""
    readonly property var repositories: tracker?.repositories ?? []
    // The repository Prioritise ranks: the one picked, else the only one
    // followed, whose picker is not shown.
    readonly property string ranking: repository !== "" ? repository : repositories.length === 1 ? repositories[0].repository : ""
    // What the list is ordered by: "priority" (its `priority:` label, then
    // newest activity), "updated" (newest activity), "newest" or "oldest"
    // (when opened).
    property string order: "priority"
    // Words every listed issue matches, in its number, title, author, labels,
    // milestone or assignees.
    property string search: ""
    readonly property var issues: sorted((tracker?.issues ?? []).filter(issue => (repository === "" || issue.repository === repository) && matches(issue, search)), order)
    property string selected: ""
    readonly property var issue: issues.find(each => each.key === selected) ?? null
    // The picked issue with its body, read when it is opened.
    property var opened: null
    // Whether that read is still under way; a refused one has ended too.
    property bool reading: false
    // "issues" or "proposals".
    property string view: "issues"
    property string refusal: ""
    readonly property var runs: tracker?.runs ?? []
    readonly property int proposed: runs.filter(run => run.status === "proposed").length
    // "implement:<key>" → the thread last started for it.
    readonly property var threads: tracker?.threads ?? ({})
    // Without room for an issue beside the list, it goes below it.
    readonly property bool narrow: width < 560 * Math.max(1, Theme.fontScale)
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color border: Theme.palette.color("border", "#27272a")
    readonly property color warningColor: Theme.palette.color("warning", "#f59e0b")
    readonly property color successColor: Theme.palette.color("success", "#22c55e")

    // A priority label's rank: critical first, an issue without one last.
    function priorityRank(issue) {
        const ranks = ["critical", "high", "medium", "low"];
        for (const label of issue.labels ?? []) {
            const match = /^priority:\s*(\w+)/i.exec(label);
            const rank = match ? ranks.indexOf(match[1].toLowerCase()) : -1;
            if (rank >= 0)
                return rank;
        }
        return ranks.length;
    }

    // Newest first for timestamps GitHub gives as ISO strings.
    function newer(a, b) {
        return (b ?? "").localeCompare(a ?? "");
    }

    // The issues in `order`, each repository's kept together in the order the
    // tracker lists them, so the list's repository headings stay one per group.
    // Ties keep the tracker's order (newest activity first).
    function sorted(issues, order) {
        const groups = [];
        for (const issue of issues) {
            if (!groups.includes(issue.repository))
                groups.push(issue.repository);
        }
        const compare = (a, b) => {
            switch (order) {
            case "priority":
                return page.priorityRank(a) - page.priorityRank(b) || page.newer(a.updatedAt, b.updatedAt);
            case "updated":
                return page.newer(a.updatedAt, b.updatedAt);
            case "newest":
                return page.newer(a.createdAt, b.createdAt);
            case "oldest":
                return page.newer(b.createdAt, a.createdAt);
            default:
                return 0;
            }
        };
        return issues.slice().sort((a, b) => groups.indexOf(a.repository) - groups.indexOf(b.repository) || compare(a, b));
    }

    function matches(issue, search) {
        const words = search.toLowerCase().split(/\s+/).filter(word => word.length > 0);
        if (words.length === 0)
            return true;
        const text = [issue.title, issue.author, issue.milestone].concat(issue.labels ?? [], issue.assignees ?? []).filter(part => part).join(" ").toLowerCase();
        // "#7" is that issue, not #70; a bare word also finds a number it is part of.
        return words.every(word => /^#\d+$/.test(word) ? word === "#" + issue.number : text.includes(word) || String(issue.number).includes(word));
    }

    function follow() {
        const watches = {};
        for (const environment of page.plugin.environments) {
            watches[environment] = page.watches[environment] ?? page.plugin.watch("tracker", value => {
                const next = Object.assign({}, page.byEnvironment);
                next[environment] = value;
                page.byEnvironment = next;
            }, environment);
        }
        for (const environment of Object.keys(page.watches)) {
            if (watches[environment] === undefined)
                page.plugin.unwatch(page.watches[environment]);
        }
        page.watches = watches;
        if (!page.plugin.environments.includes(page.environment))
            page.environment = page.plugin.environments[0] ?? "";
    }

    function start(method, input) {
        page.refusal = "";
        page.plugin.call(method, input, (result, error) => {
            if (error)
                page.refusal = error;
        }, page.environment);
    }

    // Reads the picked issue in full; an answer for an issue no longer picked
    // is dropped. Looked up by key, not through the `issue` binding, which has
    // not caught up when `selected` first changes.
    function openIssue() {
        page.opened = null;
        const issue = page.issues.find(each => each.key === page.selected) ?? null;
        page.reading = issue !== null;
        if (!issue)
            return;
        page.plugin.call("issue", {
            repository: issue.repository,
            number: issue.number
        }, (result, error) => {
            if (page.selected !== issue.key)
                return;
            page.reading = false;
            if (error)
                page.refusal = error;
            else
                page.opened = result;
        }, page.environment);
    }

    function openThread(thread) {
        page.plugin.openThread(thread.threadId ?? thread, page.environment);
    }

    // How a thread's last turn went.
    function threadStatus(thread) {
        switch (thread.status) {
        case "running":
            return qsTr("running");
        case "completed":
            return qsTr("done");
        case "failed":
            return qsTr("failed");
        case "interrupted":
            return qsTr("stopped");
        default:
            return thread.status;
        }
    }

    function runStatus(run) {
        switch (run.status) {
        case "running":
            return qsTr("Running");
        case "proposed":
            return qsTr("Waiting for you");
        case "applying":
            return qsTr("Applying…");
        case "applied":
            return qsTr("Applied");
        case "done":
            return qsTr("Nothing to apply");
        case "discarded":
            return qsTr("Dismissed");
        case "failed":
            return qsTr("Failed");
        default:
            return run.status;
        }
    }

    function runTitle(run) {
        if (run.title)
            return run.title;
        switch (run.action) {
        case "prioritise":
            return qsTr("Prioritise %1").arg(run.repository);
        case "followUp":
            return qsTr("Follow up on %1#%2").arg(run.repository).arg(run.number);
        case "summarise":
            return qsTr("Summarise %1#%2").arg(run.repository).arg(run.number);
        default:
            return run.action;
        }
    }

    function environmentLabel(environment) {
        const known = (Shell.state.mcPlugins?.environments ?? []).find(each => each.id === environment);
        return known?.label ?? environment;
    }

    function date(value) {
        return Format.date(value);
    }

    function issueMeta(issue) {
        const parts = [];
        if (issue.author)
            parts.push(issue.author);
        if (issue.labels.length > 0)
            parts.push(issue.labels.join(", "));
        if (issue.updatedAt)
            parts.push(qsTr("updated %1").arg(date(issue.updatedAt)));
        return parts.join(" · ");
    }

    objectName: "issueTrackerPage"
    implicitWidth: 900
    implicitHeight: 600
    onIssuesChanged: if (issue === null && issues.length > 0)
        selected = issues[0].key
    onSelectedChanged: openIssue()
    Component.onCompleted: follow()

    Connections {
        target: page.plugin

        function onEnvironmentsChanged() {
            page.follow();
        }
    }

    // Scrolls once the bar's wrapped rows leave too little height for the rest.
    Flickable {
        id: pane

        anchors.fill: parent
        contentHeight: Math.max(height, page.narrow ? top.implicitHeight + 360 : 0)
        interactive: contentHeight > height
        boundsBehavior: Flickable.StopAtBounds

        // Gone while the page does not scroll: it would lie over the bars in it.
        ScrollBar.vertical: ScrollBar {
            id: pageBar

            policy: pane.interactive ? ScrollBar.AsNeeded : ScrollBar.AlwaysOff
        }
    }

    ColumnLayout {
        parent: pane.contentItem
        width: pane.width
        height: pane.contentHeight
        spacing: 0

        Rectangle {
            id: top

            Layout.fillWidth: true
            implicitHeight: bar.implicitHeight + 20
            color: Theme.palette.color("surface", "#18181b")

            Rectangle {
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.bottom: parent.bottom
                height: 1
                color: page.border
            }

            ColumnLayout {
                id: bar

                anchors.left: parent.left
                anchors.right: parent.right
                anchors.top: parent.top
                anchors.topMargin: 10
                anchors.leftMargin: 16
                anchors.rightMargin: 16
                spacing: 6

                GridLayout {
                    id: head

                    // The controls go below what is followed once it has too little room beside them.
                    readonly property bool stacked: bar.width < controls.wanted + 240 * Math.max(1, Theme.fontScale)

                    Layout.fillWidth: true
                    columns: stacked ? 1 : 2
                    columnSpacing: 8
                    rowSpacing: 6

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: 8

                        StatusIcon {
                            visible: page.tracker === null ? page.environment.length > 0 : page.tracker.looking === true
                            name: "circle-dashed"
                            motion: page.tracker === null ? "pulse" : "spin"
                            size: Theme.icon.sm
                            color: page.muted
                        }

                        Text {
                            objectName: "issueTrackerFollowing"
                            Layout.fillWidth: true
                            text: {
                                if (page.tracker === null)
                                    return qsTr("Waiting for the tracker…");
                                const parts = [qsTr("%n open issue(s)", "", page.issues.length)];
                                if (page.tracker.looking)
                                    parts.push(qsTr("looking…"));
                                else if (page.tracker.checkedAt)
                                    parts.push(qsTr("looked %1").arg(page.date(page.tracker.checkedAt)));
                                return parts.join("  ·  ");
                            }
                            color: page.muted
                            elide: head.stacked ? Text.ElideNone : Text.ElideRight
                            wrapMode: head.stacked ? Text.Wrap : Text.NoWrap
                            font.pixelSize: Theme.type.meta.size
                        }
                    }

                    Flow {
                        id: controls

                        readonly property real wanted: Math.ceil(Array.from(children).filter(child => child.visible).reduce((sum, child) => sum + child.width + spacing, -spacing))

                        Layout.fillWidth: head.stacked
                        Layout.preferredWidth: wanted
                        spacing: 8

                        ShellComboBox {
                            objectName: "issueTrackerRepository"
                            visible: page.repositories.length > 1
                            outline: true
                            implicitWidth: Math.min(200 * Math.max(1, Theme.fontScale), bar.width)
                            model: [qsTr("All repositories")].concat(page.repositories.map(each => each.repository))
                            currentIndex: page.repositories.findIndex(each => each.repository === page.repository) + 1
                            Accessible.name: qsTr("Repository")
                            onActivated: index => page.repository = index === 0 ? "" : page.repositories[index - 1].repository
                        }

                        ShellComboBox {
                            visible: page.plugin.environments.length > 1
                            outline: true
                            implicitWidth: Math.min(180 * Math.max(1, Theme.fontScale), bar.width)
                            model: page.plugin.environments.map(environment => page.environmentLabel(environment))
                            currentIndex: page.plugin.environments.indexOf(page.environment)
                            Accessible.name: qsTr("Machine")
                            onActivated: index => page.environment = page.plugin.environments[index]
                        }

                        ShellButton {
                            objectName: "issueTrackerIssues"
                            subtle: page.view !== "issues"
                            text: qsTr("Issues")
                            onClicked: page.view = "issues"
                        }

                        ShellButton {
                            objectName: "issueTrackerProposals"
                            subtle: page.view !== "proposals"
                            text: page.proposed > 0 ? qsTr("Proposals (%1)").arg(page.proposed) : qsTr("Proposals")
                            onClicked: page.view = "proposals"
                        }

                        ShellButton {
                            objectName: "issueTrackerRefresh"
                            subtle: true
                            enabled: page.tracker !== null && !page.tracker.looking
                            text: qsTr("Look now")
                            onClicked: page.start("refresh", {})
                        }

                        ShellButton {
                            objectName: "issueTrackerPrioritise"
                            // The whole repository's queue, whatever the search shows.
                            enabled: page.ranking !== "" && (page.tracker?.issues ?? []).some(issue => issue.repository === page.ranking)
                            text: qsTr("Prioritise")
                            Accessible.description: qsTr("Starts the prioritising agent on this repository's queue")
                            onClicked: page.start("prioritise", {
                                repository: page.ranking
                            })
                        }
                    }
                }

                GridLayout {
                    Layout.fillWidth: true
                    columns: page.narrow ? 1 : 2
                    columnSpacing: 8
                    rowSpacing: 6

                    ShellTextField {
                        objectName: "issueTrackerSearch"
                        Layout.fillWidth: true
                        placeholderText: page.narrow ? qsTr("Search issues") : qsTr("Search by number, title, author or label")
                        text: page.search
                        Accessible.name: qsTr("Search issues")
                        onTextEdited: page.search = text
                        Keys.onEscapePressed: event => {
                            if (text.length === 0) {
                                event.accepted = false;
                                return;
                            }
                            page.search = "";
                            text = "";
                        }
                    }

                    ShellComboBox {
                        id: orderPicker

                        readonly property var orders: ["priority", "updated", "newest", "oldest"]

                        objectName: "issueTrackerOrder"
                        outline: true
                        implicitWidth: Math.min(200 * Math.max(1, Theme.fontScale), bar.width)
                        model: [qsTr("Priority"), qsTr("Recently updated"), qsTr("Newest"), qsTr("Oldest")]
                        currentIndex: orders.indexOf(page.order)
                        Accessible.name: qsTr("Sort by")
                        onActivated: index => page.order = orders[index]
                    }
                }

                Text {
                    objectName: "issueTrackerProblem"
                    Layout.fillWidth: true
                    visible: text.length > 0
                    text: page.refusal || (page.tracker?.problem ?? "")
                    color: page.warningColor
                    wrapMode: Text.Wrap
                    font.pixelSize: Theme.type.meta.size
                }
            }
        }

        Item {
            Layout.fillWidth: true
            Layout.fillHeight: true
            // Beside the page's own bar, so it does not cover the bars in here.
            Layout.rightMargin: pane.interactive ? pageBar.width : 0

            GridLayout {
                id: content

                anchors.fill: parent
                visible: page.view === "issues"
                columns: page.narrow ? 1 : 3
                columnSpacing: 0
                rowSpacing: 0

                ListView {
                    id: list

                    objectName: "issueTrackerList"
                    Layout.fillWidth: page.narrow
                    Layout.preferredWidth: Math.min(400, page.width * 0.42)
                    Layout.fillHeight: !page.narrow
                    // An empty list has the room to say why: there is no issue below it.
                    Layout.preferredHeight: page.issues.length === 0 ? content.height : Math.min(content.height * 0.4, Math.max(120, contentHeight))
                    clip: true
                    model: page.issues
                    // Picked once the list has room to show it: a list without any would
                    // scroll the row's end into view, and open past it.
                    currentIndex: height > 0 ? page.issues.findIndex(each => each.key === page.selected) : -1
                    keyNavigationEnabled: true
                    boundsBehavior: Flickable.StopAtBounds
                    onCurrentIndexChanged: if (currentIndex >= 0 && activeFocus)
                        page.selected = page.issues[currentIndex].key

                    ScrollBar.vertical: ScrollBar {}

                    delegate: Column {
                        id: entry

                        required property var modelData
                        required property int index

                        width: ListView.view.width

                        // The first issue of a repository names it.
                        Text {
                            width: entry.width
                            visible: page.repository === "" && (entry.index === 0 || page.issues[entry.index - 1]?.repository !== entry.modelData.repository)
                            leftPadding: 16
                            topPadding: entry.index > 0 ? 14 : 10
                            bottomPadding: 4
                            text: entry.modelData.repository
                            elide: Text.ElideRight
                            color: page.muted
                            font.pixelSize: Theme.type.caption.size
                            font.weight: Font.Medium
                            font.capitalization: Font.AllUppercase
                        }

                        ItemDelegate {
                            id: row

                            readonly property var modelData: entry.modelData

                            objectName: "issueTracker:" + modelData.key
                            width: entry.width
                            leftPadding: 16
                            rightPadding: 12
                            topPadding: 6
                            bottomPadding: 6
                            highlighted: modelData.key === page.selected
                            Accessible.name: qsTr("%1 %2").arg(modelData.key).arg(modelData.title ?? "")
                            onClicked: {
                                page.selected = modelData.key;
                                list.currentIndex = entry.index;
                                list.forceActiveFocus();
                            }

                            background: Rectangle {
                                color: row.highlighted ? Theme.palette.color("sidebarRowSelected", "#27272a") : row.hovered ? Theme.palette.color("sidebarRowHover", "#1f1f23") : "transparent"
                            }

                            contentItem: Column {
                                spacing: 2

                                Text {
                                    width: parent.width
                                    text: "#" + row.modelData.number + "  " + (row.modelData.title ?? "")
                                    color: page.foreground
                                    elide: Text.ElideRight
                                    font.pixelSize: Theme.type.body.size
                                }

                                Text {
                                    width: parent.width
                                    text: page.issueMeta(row.modelData)
                                    color: page.muted
                                    elide: Text.ElideRight
                                    font.pixelSize: Theme.type.caption.size
                                }
                            }
                        }
                    }

                    // An empty list says why: not heard from yet, still looking, or nothing open.
                    Text {
                        objectName: "issueTrackerListEmpty"
                        anchors.centerIn: parent
                        width: parent.width - 48
                        visible: page.issues.length === 0
                        text: page.tracker === null ? qsTr("Waiting for the tracker…") : page.search.trim() !== "" && (page.tracker.issues ?? []).length > 0 ? qsTr("No open issue matches “%1”.").arg(page.search.trim()) : page.tracker.looking ? qsTr("Looking at GitHub…") : qsTr("No open issues here. Pick the repositories to follow in the tracker's settings if that is a surprise.")
                        color: page.muted
                        wrapMode: Text.Wrap
                        horizontalAlignment: Text.AlignHCenter
                        font.pixelSize: Theme.type.body.size
                    }
                }

                Rectangle {
                    Layout.fillWidth: page.narrow
                    Layout.fillHeight: !page.narrow
                    Layout.preferredWidth: 1
                    Layout.preferredHeight: 1
                    color: page.border
                }

                // The issue picked in the list, and what can be started from it.
                Flickable {
                    id: detail

                    objectName: "issueTrackerDetail"
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    clip: true
                    contentHeight: about.implicitHeight + 32
                    boundsBehavior: Flickable.StopAtBounds

                    ScrollBar.vertical: ScrollBar {}

                    ColumnLayout {
                        id: about

                        readonly property var issue: page.opened ?? page.issue
                        readonly property var thread: issue ? page.threads["implement:" + issue.key] : undefined

                        x: 20
                        y: 16
                        width: detail.width - 40
                        visible: issue !== null
                        spacing: 10

                        Text {
                            Layout.fillWidth: true
                            text: about.issue ? about.issue.key + "  " + (about.issue.title ?? "") : ""
                            color: page.foreground
                            wrapMode: Text.Wrap
                            font.pixelSize: Theme.type.title.size
                            font.weight: Font.Medium
                        }

                        GridLayout {
                            Layout.fillWidth: true
                            columns: page.narrow ? 1 : 2
                            columnSpacing: 8
                            rowSpacing: 6

                            Text {
                                Layout.fillWidth: true
                                text: {
                                    const issue = about.issue;
                                    if (!issue)
                                        return "";
                                    const parts = [page.issueMeta(issue)];
                                    if (issue.milestone)
                                        parts.push(qsTr("milestone %1").arg(issue.milestone));
                                    if (issue.assignees.length > 0)
                                        parts.push(qsTr("assigned to %1").arg(issue.assignees.join(", ")));
                                    if (issue.blockedBy.length > 0)
                                        parts.push(qsTr("blocked by %1").arg(issue.blockedBy.map(each => each.repository + "#" + each.number).join(", ")));
                                    if (issue.subIssues.total > 0)
                                        parts.push(qsTr("%1 of %2 sub-issues done").arg(issue.subIssues.completed).arg(issue.subIssues.total));
                                    return parts.filter(part => part.length > 0).join(" · ");
                                }
                                color: page.muted
                                wrapMode: Text.Wrap
                                font.pixelSize: Theme.type.meta.size
                            }

                            ShellButton {
                                subtle: true
                                text: qsTr("Open on GitHub")
                                onClicked: Shell.openWebLink(about.issue.url)
                            }
                        }

                        Flow {
                            Layout.fillWidth: true
                            spacing: 8

                            ShellButton {
                                objectName: "issueTrackerFollowUp"
                                subtle: true
                                text: qsTr("Ask follow-up")
                                Accessible.description: qsTr("Starts the follow-up agent to draft a question for this issue's reporter")
                                onClicked: page.start("followUp", {
                                    repository: about.issue.repository,
                                    number: about.issue.number
                                })
                            }

                            ShellButton {
                                objectName: "issueTrackerSummarise"
                                subtle: true
                                text: qsTr("Summarise")
                                Accessible.description: qsTr("Starts the summarising agent on this issue")
                                onClicked: page.start("summarise", {
                                    repository: about.issue.repository,
                                    number: about.issue.number
                                })
                            }

                            ShellButton {
                                objectName: "issueTrackerImplementThread"
                                visible: about.thread !== undefined
                                subtle: true
                                text: visible ? qsTr("Last implement: %1").arg(page.threadStatus(about.thread)) : ""
                                Accessible.description: qsTr("Opens the thread last started to implement this issue")
                                onClicked: page.openThread(about.thread)
                            }

                            ShellButton {
                                objectName: "issueTrackerImplement"
                                text: qsTr("Implement")
                                Accessible.description: qsTr("Starts the implementing agent on this issue in a worktree of its own")
                                onClicked: page.start("implement", {
                                    repository: about.issue.repository,
                                    number: about.issue.number
                                })
                            }
                        }

                        Text {
                            Layout.fillWidth: true
                            visible: (about.issue?.pullRequests ?? []).length > 0
                            text: about.issue ? qsTr("Closing pull requests: %1").arg(about.issue.pullRequests.map(each => each.repository + "#" + each.number + " (" + (each.state ?? "") + ")").join(", ")) : ""
                            color: page.muted
                            wrapMode: Text.Wrap
                            font.pixelSize: Theme.type.meta.size
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 6

                            StatusIcon {
                                visible: page.reading
                                name: "circle-dashed"
                                motion: "spin"
                                size: Theme.icon.sm
                                color: page.muted
                            }

                            Text {
                                objectName: "issueTrackerBody"
                                Layout.fillWidth: true
                                text: about.issue?.body ?? (page.reading ? qsTr("Reading…") : "")
                                color: page.foreground
                                wrapMode: Text.Wrap
                                textFormat: Text.PlainText
                                font.pixelSize: Theme.type.body.size
                            }
                        }
                    }
                }
            }

            // Every triage run, newest first. A proposed one waits here: applying
            // it is what reaches GitHub, dismissing it reaches nothing.
            ListView {
                id: runsList

                objectName: "issueTrackerRuns"
                anchors.fill: parent
                visible: page.view === "proposals"
                clip: true
                model: page.runs
                boundsBehavior: Flickable.StopAtBounds

                ScrollBar.vertical: ScrollBar {}

                delegate: Column {
                    id: run

                    required property var modelData

                    objectName: "issueTrackerRun:" + modelData.id
                    width: ListView.view.width
                    spacing: 6

                    // Padding around an inner column: a delegate's own content
                    // starts at its top-left.
                    Item {
                        width: parent.width
                        implicitHeight: told.implicitHeight + 18

                        ColumnLayout {
                            id: told

                            x: 20
                            y: 14
                            width: parent.width - 40
                            spacing: 6

                            // Narrow, the title has a row to itself, and so do the buttons.
                            GridLayout {
                                Layout.fillWidth: true
                                columns: page.narrow ? 3 : 4
                                columnSpacing: 8
                                rowSpacing: 6

                                Text {
                                    Layout.fillWidth: true
                                    Layout.columnSpan: page.narrow ? 3 : 1
                                    text: page.runTitle(run.modelData)
                                    color: page.foreground
                                    elide: page.narrow ? Text.ElideNone : Text.ElideRight
                                    wrapMode: page.narrow ? Text.Wrap : Text.NoWrap
                                    font.pixelSize: Theme.type.prose.size
                                    font.weight: Font.Medium
                                }

                                StatusIcon {
                                    visible: run.modelData.status === "running" || run.modelData.status === "applying"
                                    agentState: "working"
                                    listRow: run
                                    size: Theme.icon.sm
                                }

                                Text {
                                    Layout.fillWidth: page.narrow
                                    text: page.runStatus(run.modelData)
                                    color: run.modelData.status === "proposed" ? page.warningColor : run.modelData.status === "applied" ? page.successColor : page.muted
                                    font.pixelSize: Theme.type.meta.size
                                }

                                Flow {
                                    readonly property real wanted: Math.ceil(Array.from(children).filter(child => child.visible).reduce((sum, child) => sum + child.width + spacing, -spacing))

                                    Layout.fillWidth: page.narrow
                                    Layout.preferredWidth: wanted
                                    Layout.columnSpan: page.narrow ? 3 : 1
                                    spacing: 8

                                    ShellButton {
                                        subtle: true
                                        text: qsTr("Thread")
                                        Accessible.description: qsTr("Opens this run's thread")
                                        onClicked: page.openThread(run.modelData.threadId)
                                    }

                                    ShellButton {
                                        objectName: "issueTrackerDiscard:" + run.modelData.id
                                        visible: run.modelData.status === "proposed" || run.modelData.status === "done"
                                        subtle: true
                                        text: qsTr("Dismiss")
                                        onClicked: page.start("discard", {
                                            runId: run.modelData.id
                                        })
                                    }

                                    ShellButton {
                                        objectName: "issueTrackerApply:" + run.modelData.id
                                        visible: run.modelData.status === "proposed"
                                        text: qsTr("Apply")
                                        Accessible.description: qsTr("Sends this proposal to GitHub: its labels and comments")
                                        onClicked: page.start("apply", {
                                            runId: run.modelData.id
                                        })
                                    }
                                }
                            }

                            Text {
                                Layout.fillWidth: true
                                visible: (run.modelData.summary ?? "") !== ""
                                text: run.modelData.summary ?? ""
                                color: page.foreground
                                wrapMode: Text.Wrap
                                font.pixelSize: Theme.type.body.size
                            }

                            Text {
                                Layout.fillWidth: true
                                visible: (run.modelData.error ?? "") !== ""
                                text: run.modelData.error ?? ""
                                color: page.warningColor
                                wrapMode: Text.Wrap
                                font.pixelSize: Theme.type.meta.size
                            }

                            Repeater {
                                model: run.modelData.report?.items ?? []

                                delegate: Column {
                                    id: entry

                                    required property var modelData
                                    required property int index

                                    Layout.fillWidth: true
                                    spacing: 2

                                    Text {
                                        width: parent.width
                                        text: {
                                            const parts = [qsTr("%1. %2#%3").arg(entry.index + 1).arg(entry.modelData.repository).arg(entry.modelData.number)];
                                            if (entry.modelData.priority)
                                                parts.push(entry.modelData.priority);
                                            if ((entry.modelData.labels ?? []).length > 0)
                                                parts.push(entry.modelData.labels.join(", "));
                                            if ((entry.modelData.duplicates ?? []).length > 0)
                                                parts.push(qsTr("duplicates %1").arg(entry.modelData.duplicates.map(each => "#" + each).join(", ")));
                                            if (entry.modelData.reason)
                                                parts.push(entry.modelData.reason);
                                            return parts.join(" · ");
                                        }
                                        color: page.foreground
                                        wrapMode: Text.Wrap
                                        font.pixelSize: Theme.type.meta.size
                                    }

                                    Text {
                                        width: parent.width
                                        leftPadding: 16
                                        visible: (entry.modelData.comment ?? "") !== ""
                                        text: entry.modelData.comment ?? ""
                                        color: page.muted
                                        wrapMode: Text.Wrap
                                        textFormat: Text.PlainText
                                        font.pixelSize: Theme.type.meta.size
                                    }
                                }
                            }
                        }
                    }

                    Rectangle {
                        width: parent.width
                        height: 1
                        color: page.border
                    }
                }

                Text {
                    anchors.centerIn: parent
                    width: parent.width - 48
                    visible: page.runs.length === 0 && page.tracker !== null
                    text: qsTr("No triage runs yet. Prioritise a repository, or ask for a follow-up or a summary from an issue.")
                    color: page.muted
                    wrapMode: Text.Wrap
                    horizontalAlignment: Text.AlignHCenter
                    font.pixelSize: Theme.type.body.size
                }
            }
        }
    }
}
