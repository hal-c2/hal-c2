pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// The Reviews page: the reviews of every MC that runs code-review, by state, and
// the one picked with its verdict, summary, checks and comments, and what can be done
// with it. Follows each MC's `reviews` topic, and reads the picked review's findings
// by its `review` call.
Item {
    id: page

    property var plugin
    // environment → the last value of its `reviews` topic.
    property var byEnvironment: ({})
    // environment → its watch.
    property var watches: ({})
    readonly property var reviews: {
        const all = [];
        for (const environment of plugin.environments) {
            for (const review of byEnvironment[environment]?.reviews ?? [])
                all.push(Object.assign({ environment: environment, id: environment + "|" + review.key }, review));
        }
        return all.sort((a, b) => page.order.indexOf(a.status) - page.order.indexOf(b.status));
    }
    readonly property var order: ["running", "queued", "publishing", "waiting", "failed", "kept", "ready", "published"]
    // What the list is narrowed to, as typed in the search field once typing pauses.
    property string query: ""
    // The reviews the list shows: those matching every word of the query. `#83` is that
    // pull request only; a bare `83` is it too, or a title or branch that names 83.
    readonly property var shown: {
        const words = page.query.trim().toLowerCase().split(/\s+/).filter(word => word.length > 0);
        if (words.length === 0)
            return page.reviews;
        return page.reviews.filter(review => {
            const text = [review.title, review.repository, review.author, review.headBranch, review.baseBranch].filter(part => part).join(" ").toLowerCase();
            return words.every(word => {
                if (/^#\d+$/.test(word))
                    return review.number === Number(word.slice(1));
                return (/^\d+$/.test(word) && review.number === Number(word)) || text.includes(word);
            });
        });
    }
    property string selected: ""
    // The picked review as the list has it, without its findings.
    readonly property var listed: reviews.find(review => review.id === selected) ?? null
    // The picked review read by the MC's `review` call, findings included, and which
    // read is the latest: an answer to an older one is dropped.
    property var opened: null
    property int openAsk: 0
    // Whether findings of the picked review have been read, if not its newest ones.
    readonly property bool read: listed !== null && opened !== null && opened.key === listed.key && opened.environment === listed.environment
    // The picked review with the findings last read for it, the list's fresh metadata
    // (status, headline) beside them. When the list names a newer version than the one
    // read, the older findings stay shown, with their own version so that what is
    // published is what was seen, until the read of the newer ones answers; the pane
    // never blanks. Another review shows its list entry until its own read lands.
    readonly property var review: {
        const listed = page.listed;
        if (listed === null)
            return null;
        if (!page.read)
            return listed;
        const opened = page.opened;
        return Object.assign({}, listed, {
            version: opened.version,
            summary: opened.summary,
            comments: opened.comments,
            general: opened.general,
            validation: opened.validation
        });
    }
    // What decides the findings to read: the picked review and its version.
    readonly property string wanted: listed === null ? "" : listed.id + "|" + (listed.version ?? "")
    // Whether that read is under way.
    property bool opening: false
    // Why the last action from this page failed, until the next one.
    property string refusal: ""
    property int busy: 0
    // How many of the MCs asked to look for pull requests have yet to answer.
    property int looking: 0
    // Whether no MC has said yet which reviews it has.
    readonly property bool waiting: plugin.environments.length > 0 && !plugin.environments.some(environment => byEnvironment[environment])
    readonly property bool several: plugin.environments.length > 1
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color border: Theme.palette.color("border", "#27272a")
    readonly property color errorColor: Theme.palette.color("error", "#ef4444")
    readonly property color warningColor: Theme.palette.color("warning", "#f59e0b")

    function follow() {
        const watches = {};
        for (const environment of page.plugin.environments) {
            watches[environment] = page.watches[environment] ?? page.plugin.watch("reviews", value => {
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
    }

    // Reads the picked review's findings, which the `reviews` list leaves out.
    function open() {
        const listed = page.listed;
        const ask = ++page.openAsk;
        page.opening = listed !== null;
        if (listed === null)
            return;
        page.plugin.call("review", {
            key: listed.key
        }, (result, error) => {
            if (ask !== page.openAsk)
                return;
            page.opening = false;
            if (error)
                page.refusal = error;
            else
                page.opened = Object.assign({ environment: listed.environment }, result);
        }, listed.environment);
    }

    // Calls the MC part of `environment`; what it refuses is shown above the list.
    function ask(method, input, environment, done) {
        page.refusal = "";
        page.busy += 1;
        page.plugin.call(method, input, (result, error) => {
            page.busy -= 1;
            if (error)
                page.refusal = error;
            if (done)
                done();
        }, environment);
    }

    // Has every MC look for pull requests now.
    function look() {
        for (const environment of page.plugin.environments) {
            page.looking += 1;
            page.ask("refresh", {}, environment, () => page.looking -= 1);
        }
    }

    function environmentLabel(environment) {
        const known = (Shell.state.mcPlugins?.environments ?? []).find(each => each.id === environment);
        return known?.label ?? environment;
    }

    function statusText(status) {
        switch (status) {
        case "running":
            return qsTr("Reviewing");
        case "queued":
            return qsTr("Queued");
        case "waiting":
            return qsTr("Waiting to publish");
        case "publishing":
            return qsTr("Publishing");
        case "failed":
            return qsTr("Failed");
        case "kept":
            return qsTr("Kept in HAL-C2");
        case "ready":
            return qsTr("Not reviewed");
        case "published":
            return qsTr("Published");
        default:
            return status;
        }
    }

    function verdictText(verdict) {
        if (verdict === "approve")
            return qsTr("Approve");
        if (verdict === "request-changes")
            return qsTr("Request changes");
        if (verdict === "comment")
            return qsTr("Comment");
        return "";
    }

    function verdictColor(verdict) {
        if (verdict === "approve")
            return Theme.palette.color("success", "#22c55e");
        if (verdict === "request-changes")
            return page.warningColor;
        return page.muted;
    }

    // Where another of the user's machines has the pull request's head.
    function elsewhereText(elsewhere) {
        const where = page.elsewhereWhere(elsewhere);
        return elsewhere.away ? qsTr("%1, out of reach").arg(where) : where;
    }

    function elsewhereWhere(elsewhere) {
        switch (elsewhere.status) {
        case "running":
            return qsTr("Reviewing on %1").arg(elsewhere.machine);
        case "queued":
            return qsTr("Queued on %1").arg(elsewhere.machine);
        case "failed":
            return qsTr("Failed on %1").arg(elsewhere.machine);
        default:
            return qsTr("Reviewed on %1").arg(elsewhere.machine);
        }
    }

    // The commit the user's approval of `review` vouches for: an approval binds the
    // head, its base and their merge-base, and travels as that binding.
    function approvedHead(review) {
        return review.approved?.headSha ?? review.approved ?? "";
    }

    // A pull request nobody trusted is reviewed only as the user approved it.
    function gated(review) {
        return (review.untrusted ?? "").length > 0 && page.approvedHead(review) !== review.headSha && !["running", "queued", "publishing"].includes(review.status);
    }

    // A review kept for a push that only rebased the change it reviewed.
    function carriedText(carried) {
        return qsTr("Carried over from %1: the push only rebased the reviewed change").arg((carried.from ?? "").slice(0, 7));
    }

    // Why a review is where it is, in a few words.
    function note(review) {
        if (review.elsewhere)
            return page.elsewhereText(review.elsewhere);
        if (review.status === "failed")
            return review.error ?? "";
        if (review.status === "waiting" && review.publishError)
            return qsTr("Publishing failed: %1").arg(review.publishError);
        if (review.carried)
            return page.carriedText(review.carried);
        if (review.status === "published" && review.publishNote)
            return review.publishNote;
        if (page.gated(review))
            return qsTr("%1 Approve it to review this commit.").arg(review.untrusted);
        // A review held for a machine out of reach has no time: it waits for the machine.
        if (review.limited && review.limited.until)
            return qsTr("Held back until %1: %2").arg(page.time(review.limited.until)).arg(review.limited.reason);
        if (review.limited)
            return qsTr("Held back: %1").arg(review.limited.reason);
        if (review.changed)
            return qsTr("Changed since its review");
        if (review.skipped)
            return qsTr("Skipped: %1").arg(review.skipped);
        return "";
    }

    // " · Severity" for a finding that has one, else nothing.
    function severityText(severity) {
        if (!severity)
            return "";
        return " · " + (({ high: "🔴 High", medium: "🟡 Medium", low: "🔵 Low", blocking: "🔴 High", suggestion: "🟡 Medium", nit: "🔵 Low" })[severity] ?? severity);
    }

    // Resumes a paused queue on `environment` now.
    function resume(environment) {
        page.ask("resume", {}, environment);
    }

    function time(value) {
        return Format.dateTime(value);
    }

    // A phone or a side panel: the findings go under the list.
    readonly property bool narrow: width < 560 * Math.max(1, Theme.fontScale)

    objectName: "codeReviewPage"
    implicitWidth: 900
    implicitHeight: 600
    // Read from `reviews` itself: `review` may not have caught up with it yet.
    onReviewsChanged: if (reviews.length > 0 && !reviews.some(each => each.id === selected))
        selected = reviews[0].id
    onWantedChanged: open()
    Component.onCompleted: follow()

    Connections {
        target: page.plugin

        function onEnvironmentsChanged() {
            page.follow();
        }
    }

    // A bar that wrapped may leave too little under it on a phone or in a short
    // window: the page scrolls then, and is as tall as the window otherwise.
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

        // What is watched, how the watch went, and starting a review by hand.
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

                // What starts a review sits beside what is watched, or under it and
                // wrapping where that would leave the words too little.
                GridLayout {
                    id: head

                    readonly property bool stacked: bar.width < startControls.wanted + 240 * Math.max(1, Theme.fontScale)

                    Layout.fillWidth: true
                    columns: stacked ? 1 : 2
                    columnSpacing: 8
                    rowSpacing: 6

                    Text {
                        objectName: "codeReviewWatching"
                        Layout.fillWidth: true
                        textFormat: Text.PlainText
                        text: {
                            const parts = [];
                            for (const environment of page.plugin.environments) {
                                const state = page.byEnvironment[environment];
                                if (!state)
                                    continue;
                                // Repositories grouped by when their reviews start, each one's own choice first.
                                const byMode = { automatic: [], selective: [] };
                                const own = {};
                                for (const name in state.activationByRepository ?? {})
                                    own[name.toLowerCase()] = state.activationByRepository[name];
                                for (const repository of state.watching)
                                    byMode[(own[repository.toLowerCase()] ?? state.activation) === "automatic" ? "automatic" : "selective"].push(repository);
                                const modes = [];
                                if (byMode.automatic.length > 0)
                                    modes.push(qsTr("%1, every new pull request").arg(byMode.automatic.join(", ")));
                                if (byMode.selective.length > 0)
                                    modes.push(qsTr("%1, when asked").arg(byMode.selective.join(", ")));
                                const line = modes.length > 0 ? qsTr("Watching %1").arg(modes.join("; ")) : qsTr("Watching no repositories, %1").arg(state.activation === "automatic" ? qsTr("every new pull request") : qsTr("when asked"));
                                parts.push(page.several ? page.environmentLabel(environment) + ": " + line : line);
                            }
                            return parts.join("  ·  ");
                        }
                        color: page.muted
                        elide: head.stacked ? Text.ElideNone : Text.ElideRight
                        wrapMode: head.stacked ? Text.Wrap : Text.NoWrap
                        font.pixelSize: Theme.type.meta.size
                    }

                    Flow {
                        id: startControls

                        // The width of all of them on one line.
                        readonly property real wanted: Math.ceil(Array.from(children).filter(child => child.visible).reduce((sum, child) => sum + child.width + spacing, -spacing))

                        Layout.fillWidth: head.stacked
                        Layout.preferredWidth: wanted
                        spacing: 8

                        ShellComboBox {
                            id: startRepository

                            readonly property var choices: {
                                const all = [];
                                for (const environment of page.plugin.environments) {
                                    for (const repository of page.byEnvironment[environment]?.watching ?? [])
                                        all.push({ environment: environment, repository: repository, label: page.several ? repository + " (" + page.environmentLabel(environment) + ")" : repository });
                                }
                                return all;
                            }

                            objectName: "codeReviewStartRepository"
                            visible: choices.length > 0
                            outline: true
                            implicitWidth: Math.min(200 * Math.max(1, Theme.fontScale), bar.width)
                            model: choices.map(choice => choice.label)
                            Accessible.name: qsTr("Repository to review")
                        }

                        ShellTextField {
                            id: startNumber

                            objectName: "codeReviewStartNumber"
                            visible: startRepository.visible
                            implicitWidth: 90 * Math.max(1, Theme.fontScale)
                            placeholderText: qsTr("PR #")
                            inputMethodHints: Qt.ImhDigitsOnly
                            validator: IntValidator {
                                bottom: 1
                            }
                            Accessible.name: qsTr("Pull request number")
                            onAccepted: startButton.clicked()
                        }

                        ShellButton {
                            id: startButton

                            objectName: "codeReviewStart"
                            visible: startRepository.visible
                            enabled: startNumber.acceptableInput
                            text: qsTr("Review")
                            onClicked: {
                                const choice = startRepository.choices[Math.max(0, startRepository.currentIndex)];
                                const number = Number(startNumber.text);
                                page.selected = choice.environment + "|" + choice.repository + "#" + number;
                                page.ask("start", { repository: choice.repository, number: number }, choice.environment);
                                startNumber.text = "";
                            }
                        }

                        Item {
                            width: Theme.icon.sm
                            height: startButton.height
                            visible: page.looking > 0

                            StatusIcon {
                                anchors.centerIn: parent
                                name: "circle-dashed"
                                motion: "spin"
                                size: Theme.icon.sm
                                color: page.muted
                            }
                        }

                        ShellButton {
                            objectName: "codeReviewRefresh"
                            subtle: true
                            enabled: page.busy === 0
                            text: page.looking > 0 ? qsTr("Looking…") : qsTr("Look now")
                            onClicked: page.look()
                        }
                    }
                }

                Repeater {
                    model: page.plugin.environments

                    delegate: GridLayout {
                        id: problemRow

                        required property string modelData
                        readonly property var state: page.byEnvironment[modelData] ?? null
                        // Until when reviews are paused, if they are.
                        readonly property string pausedUntil: state?.pausedUntil ?? ""
                        readonly property string problem: {
                            if (state === null)
                                return "";
                            const parts = [];
                            if (state.problem)
                                parts.push(state.problem);
                            if (pausedUntil.length > 0)
                                parts.push(qsTr("They start again at %1.").arg(page.time(pausedUntil)));
                            if (parts.length === 0 && state.unwatched.length > 0)
                                parts.push(qsTr("No project on this MC has the remote of %1, so it is not watched.").arg(state.unwatched.join(", ")));
                            return parts.join(" ");
                        }

                        Layout.fillWidth: true
                        visible: problem.length > 0
                        columns: page.narrow ? 1 : 2
                        columnSpacing: 8
                        rowSpacing: 6

                        Text {
                            objectName: "codeReviewProblem:" + problemRow.modelData
                            Layout.fillWidth: true
                            textFormat: Text.PlainText
                            text: page.several ? page.environmentLabel(problemRow.modelData) + ": " + problemRow.problem : problemRow.problem
                            color: page.warningColor
                            wrapMode: Text.Wrap
                            font.pixelSize: Theme.type.meta.size
                        }

                        // The user may know the limit no longer holds, as after signing in to another account.
                        ShellButton {
                            objectName: "codeReviewResume:" + problemRow.modelData
                            visible: problemRow.pausedUntil.length > 0
                            enabled: page.busy === 0
                            text: qsTr("Resume now")
                            onClicked: page.resume(problemRow.modelData)
                        }
                    }
                }

                Text {
                    objectName: "codeReviewRefusal"
                    Layout.fillWidth: true
                    visible: page.refusal.length > 0
                    textFormat: Text.PlainText
                    text: page.refusal
                    color: page.errorColor
                    wrapMode: Text.Wrap
                    font.pixelSize: Theme.type.meta.size
                }
            }
        }

        GridLayout {
            id: content

            Layout.fillWidth: true
            Layout.fillHeight: true
            // Beside the page's own bar, so it does not cover the bars in here.
            Layout.rightMargin: pane.interactive ? pageBar.width : 0
            columns: page.narrow ? 1 : 3
            columnSpacing: 0
            rowSpacing: 0

            Item {
                Layout.fillWidth: page.narrow
                Layout.preferredWidth: Math.min(380, page.width * 0.4)
                Layout.fillHeight: !page.narrow
                // Over the findings: as tall as its rows, up to two fifths of the room.
                Layout.preferredHeight: Math.min(content.height * 0.4, Math.max(120, search.height + 16 + list.contentHeight))

                ColumnLayout {
                    anchors.fill: parent
                    spacing: 0

                    // Narrows the list by number, title, repository, author or branch.
                    ShellTextField {
                        id: search

                        objectName: "codeReviewSearch"
                        Layout.fillWidth: true
                        Layout.margins: 8
                        placeholderText: qsTr("Search pull requests")
                        Accessible.name: qsTr("Search pull requests")
                        onTextChanged: searchPause.restart()
                        Keys.onEscapePressed: text = ""
                        Keys.onDownPressed: list.forceActiveFocus()

                        // One filter per pause in typing, not one per key.
                        Timer {
                            id: searchPause

                            interval: 150
                            onTriggered: page.query = search.text
                        }
                    }

                    ListView {
                        id: list

                        objectName: "codeReviewList"
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        clip: true
                        model: page.shown
                        // Picked once the list has room to show it: a list without any would
                        // scroll the row's end into view, and open past it.
                        currentIndex: height > 0 ? page.shown.findIndex(review => review.id === page.selected) : -1
                        keyNavigationEnabled: true
                        boundsBehavior: Flickable.StopAtBounds
                        onCurrentIndexChanged: if (currentIndex >= 0 && activeFocus)
                            page.selected = page.shown[currentIndex].id

                        ScrollBar.vertical: ScrollBar {}

                        delegate: Column {
                            id: entry

                            required property var modelData
                            required property int index

                            width: ListView.view.width

                            // The first review of a state names it, and shows whether that
                            // state's reviews are at work or wait for a free reviewer.
                            Item {
                                width: entry.width
                                height: stateName.height
                                visible: entry.index === 0 || page.shown[entry.index - 1]?.status !== entry.modelData.status

                                Text {
                                    id: stateName

                                    leftPadding: 16
                                    topPadding: entry.index > 0 ? 14 : 10
                                    bottomPadding: 4
                                    textFormat: Text.PlainText
                                    text: page.statusText(entry.modelData.status)
                                    color: page.muted
                                    font.pixelSize: Theme.type.caption.size
                                    font.weight: Font.Medium
                                    font.capitalization: Font.AllUppercase
                                }

                                StatusIcon {
                                    x: stateName.width + 6
                                    y: stateName.topPadding + (stateName.height - stateName.topPadding - stateName.bottomPadding - height) / 2
                                    visible: ["running", "queued", "publishing"].includes(entry.modelData.status)
                                    agentState: entry.modelData.status === "queued" ? "queued" : "working"
                                    listRow: entry
                                    size: Theme.icon.sm
                                }
                            }

                            ItemDelegate {
                                id: row

                                readonly property var modelData: entry.modelData
                                readonly property int index: entry.index

                                objectName: "codeReview:" + modelData.key
                                width: entry.width
                                leftPadding: 16
                                rightPadding: 12
                                topPadding: 6
                                bottomPadding: 6
                                highlighted: modelData.id === page.selected
                                Accessible.name: qsTr("#%1 %2, %3").arg(modelData.number).arg(modelData.title).arg(page.statusText(modelData.status))
                                onClicked: {
                                    page.selected = modelData.id;
                                    list.currentIndex = index;
                                    list.forceActiveFocus();
                                }

                                background: Rectangle {
                                    color: row.highlighted ? Theme.palette.color("sidebarRowSelected", "#27272a") : row.hovered ? Theme.palette.color("sidebarRowHover", "#1f1f23") : "transparent"
                                }

                                contentItem: Column {
                                    spacing: 2

                                    RowLayout {
                                        width: parent.width
                                        spacing: 6

                                        Text {
                                            Layout.fillWidth: true
                                            textFormat: Text.PlainText
                                            text: "#" + row.modelData.number + "  " + (row.modelData.title ?? "")
                                            color: page.foreground
                                            elide: Text.ElideRight
                                            font.pixelSize: Theme.type.body.size
                                        }

                                        Text {
                                            visible: text.length > 0
                                            textFormat: Text.PlainText
                                            text: page.verdictText(row.modelData.verdict)
                                            color: page.verdictColor(row.modelData.verdict)
                                            font.pixelSize: Theme.type.caption.size
                                            font.weight: Font.Medium
                                        }
                                    }

                                    Text {
                                        width: parent.width
                                        textFormat: Text.PlainText
                                        text: {
                                            const parts = [row.modelData.repository, row.modelData.author];
                                            if (row.modelData.sandboxed)
                                                parts.push(qsTr("In a sandbox"));
                                            if (page.several)
                                                parts.push(page.environmentLabel(row.modelData.environment));
                                            return parts.filter(part => part).join(" · ");
                                        }
                                        color: page.muted
                                        elide: Text.ElideRight
                                        font.pixelSize: Theme.type.caption.size
                                    }

                                    Text {
                                        width: parent.width
                                        visible: text.length > 0
                                        textFormat: Text.PlainText
                                        text: page.note(row.modelData)
                                        color: !row.modelData.elsewhere && (row.modelData.status === "failed" || row.modelData.publishError) ? page.errorColor : page.muted
                                        elide: Text.ElideRight
                                        font.pixelSize: Theme.type.caption.size
                                    }
                                }
                            }
                        }

                        StatusIcon {
                            anchors.horizontalCenter: parent.horizontalCenter
                            anchors.bottom: noReviews.top
                            anchors.bottomMargin: Theme.space.sm
                            visible: page.waiting
                            name: "circle-dashed"
                            motion: "pulse"
                            size: Theme.icon.md
                            color: page.muted
                        }

                        Text {
                            id: noReviews

                            objectName: "codeReviewNoReviews"
                            anchors.centerIn: parent
                            width: parent.width - 48
                            visible: page.shown.length === 0
                            textFormat: Text.PlainText
                            text: page.waiting ? qsTr("Loading the reviews…") : page.reviews.length === 0 ? qsTr("No reviews yet. Pick repositories to watch in the plugin's settings, or start a review above.") : qsTr("No pull request matches %1.").arg(page.query.trim())
                            color: page.muted
                            wrapMode: Text.Wrap
                            horizontalAlignment: Text.AlignHCenter
                            font.pixelSize: Theme.type.body.size
                        }
                    }
                }
            }

            Rectangle {
                Layout.fillWidth: page.narrow
                Layout.fillHeight: !page.narrow
                Layout.preferredWidth: 1
                Layout.preferredHeight: 1
                color: page.border
            }

            // The review picked in the list.
            Flickable {
                id: detail

                objectName: "codeReviewDetail"
                Layout.fillWidth: true
                Layout.fillHeight: true
                clip: true
                contentHeight: findings.implicitHeight + 32
                boundsBehavior: Flickable.StopAtBounds

                ScrollBar.vertical: ScrollBar {}

                ColumnLayout {
                    id: findings

                    readonly property var review: page.review
                    readonly property string status: review?.status ?? ""
                    // Only a waiting review can still be published; a kept one never is.
                    readonly property bool open: status === "waiting"
                    // The head commit and base branch shown when the user opened this
                    // review, or last took in: an approval vouches for them alone, so a
                    // push or a retarget while the page is open is shown and has to be
                    // taken in before it can be approved.
                    property string seenId: ""
                    property string seenSha: ""
                    property string seenBase: ""
                    readonly property string headSha: review?.headSha ?? ""
                    readonly property string baseBranch: review?.baseBranch ?? ""
                    readonly property bool pushed: seenSha.length > 0 && headSha.length > 0 && seenSha !== headSha
                    readonly property bool retargeted: seenSha.length > 0 && seenBase !== baseBranch
                    readonly property bool moved: pushed || retargeted
                    readonly property bool approvable: review !== null && page.gated(review) && (!review.elsewhere || review.elsewhere.away === true) && seenSha.length > 0
                    // What publishing would post (the MC's `preview`), read when the user
                    // asks to publish and shown for them to confirm: the settings or
                    // GitHub may post the verdict as a comment. Null while it is read.
                    property bool confirming: false
                    property var preview: null
                    property int previewAsk: 0
                    readonly property string version: review?.version ?? ""

                    // Another review picked, or a head first known, is what is shown now.
                    function see() {
                        const id = review?.id ?? "";
                        if (id !== seenId || seenSha.length === 0) {
                            if (id !== seenId)
                                cancelPublish();
                            seenId = id;
                            seenSha = review?.headSha ?? "";
                            seenBase = review?.baseBranch ?? "";
                        }
                    }

                    // Reads what publishing would post; an older answer, from before the
                    // review changed, is dropped.
                    function readPreview() {
                        const ask = ++previewAsk;
                        preview = null;
                        page.refusal = "";
                        page.plugin.call("preview", {
                            key: review.key
                        }, (result, error) => {
                            if (ask !== findings.previewAsk)
                                return;
                            if (error) {
                                page.refusal = error;
                                findings.cancelPublish();
                            } else {
                                findings.preview = result;
                            }
                        }, review.environment);
                    }

                    function cancelPublish() {
                        ++previewAsk;
                        confirming = false;
                        preview = null;
                    }

                    // Publishes what was shown: the findings' version and the verdict of the
                    // post, which the MC refuses to post anything else under.
                    function publish() {
                        const shown = preview;
                        cancelPublish();
                        page.ask("publish", {
                            key: review.key,
                            version: shown.version,
                            verdict: shown.verdict
                        }, review.environment);
                    }

                    onReviewChanged: see()
                    onVersionChanged: if (confirming)
                        readPreview()
                    onOpenChanged: if (!open)
                        cancelPublish()
                    Component.onCompleted: see()

                    x: 20
                    y: 16
                    width: detail.width - 40
                    visible: review !== null
                    spacing: 10

                    Text {
                        objectName: "codeReviewTitle"
                        Layout.fillWidth: true
                        textFormat: Text.PlainText
                        text: findings.review ? "#" + findings.review.number + "  " + (findings.review.title ?? "") : ""
                        color: page.foreground
                        wrapMode: Text.Wrap
                        font.pixelSize: Theme.type.title.size
                        font.weight: Font.DemiBold
                    }

                    Text {
                        Layout.fillWidth: true
                        textFormat: Text.PlainText
                        text: {
                            const review = findings.review;
                            if (!review)
                                return "";
                            const where = review.headBranch && review.baseBranch ? qsTr("%1 into %2").arg(review.headBranch).arg(review.baseBranch) : "";
                            const by = review.author ? qsTr("by %1").arg(review.author) : "";
                            return [review.repository, where, by].filter(part => part.length > 0).join(" · ");
                        }
                        color: page.muted
                        wrapMode: Text.Wrap
                        font.pixelSize: Theme.type.meta.size
                    }

                    Flow {
                        Layout.fillWidth: true
                        spacing: 8

                        Text {
                            objectName: "codeReviewStatus"
                            width: Math.min(implicitWidth, parent.width)
                            wrapMode: Text.Wrap
                            textFormat: Text.PlainText
                            text: {
                                const review = findings.review;
                                if (!review)
                                    return "";
                                if (review.status === "published")
                                    return qsTr("Published %1").arg(page.time(review.publishedAt));
                                if (review.status === "running" || review.status === "queued")
                                    return page.statusText(review.status) + (review.trigger ? " · " + qsTr("asked by %1").arg(review.trigger) : "");
                                return page.statusText(review.status);
                            }
                            color: page.foreground
                            font.pixelSize: Theme.type.meta.size
                        }

                        Text {
                            objectName: "codeReviewVerdict"
                            visible: text.length > 0
                            textFormat: Text.PlainText
                            text: page.verdictText(findings.review?.verdict)
                            color: page.verdictColor(findings.review?.verdict)
                            font.pixelSize: Theme.type.meta.size
                            font.weight: Font.DemiBold
                        }

                        // A review whose agent ran in an OpenShell sandbox: every review, unless the user reviews trusted pull requests here.
                        Text {
                            objectName: "codeReviewSandboxed"
                            visible: findings.review?.sandboxed === true
                            text: qsTr("In a sandbox")
                            color: page.muted
                            font.pixelSize: Theme.type.meta.size
                        }
                    }

                    Flow {
                        Layout.fillWidth: true
                        spacing: 8

                        ShellButton {
                            objectName: "codeReviewPublish"
                            visible: findings.open && !findings.confirming
                            primary: true
                            enabled: page.busy === 0
                            text: qsTr("Publish to GitHub")
                            onClicked: {
                                findings.confirming = true;
                                findings.readPreview();
                            }
                        }

                        Item {
                            width: Theme.icon.sm
                            height: approve.height
                            visible: findings.open && findings.confirming && findings.preview === null

                            StatusIcon {
                                anchors.centerIn: parent
                                name: "circle-dashed"
                                motion: "spin"
                                size: Theme.icon.sm
                                color: page.muted
                            }
                        }

                        // How the post goes, for the user to confirm before anything is posted.
                        Text {
                            objectName: "codeReviewPublishVerdict"
                            visible: findings.open && findings.confirming
                            width: Math.min(implicitWidth, parent.width)
                            height: Math.max(approve.height, implicitHeight)
                            wrapMode: Text.Wrap
                            verticalAlignment: Text.AlignVCenter
                            textFormat: Text.PlainText
                            text: findings.preview ? qsTr("Posted as: %1").arg(page.verdictText(findings.preview.verdict)) : qsTr("Reading what will be posted…")
                            color: page.foreground
                            font.pixelSize: Theme.type.meta.size
                        }

                        ShellButton {
                            objectName: "codeReviewPublishConfirm"
                            visible: findings.open && findings.confirming
                            primary: true
                            // The post read is of the findings shown here.
                            enabled: page.busy === 0 && findings.preview !== null && findings.preview.version === findings.version
                            text: qsTr("Publish")
                            onClicked: findings.publish()
                        }

                        ShellButton {
                            objectName: "codeReviewPublishCancel"
                            visible: findings.open && findings.confirming
                            subtle: true
                            text: qsTr("Cancel")
                            onClicked: findings.cancelPublish()
                        }

                        ShellButton {
                            objectName: "codeReviewStop"
                            visible: findings.status === "running"
                            enabled: page.busy === 0
                            text: !findings.review?.sandboxed ? qsTr("Stop") : page.narrow ? qsTr("Stop and delete sandbox") : qsTr("Stop and delete the sandbox")
                            onClicked: page.ask("stop", { key: findings.review.key }, findings.review.environment)
                        }

                        ShellButton {
                            objectName: "codeReviewRetry"
                            // Another machine reviews this head; a review here would be a second one,
                            // unless that machine is out of reach and may not come back.
                            // A queued one is started now: ahead of the watch's own, and past a pause.
                            visible: findings.review !== null && (!findings.review.elsewhere || findings.review.elsewhere.away === true) && !["running", "publishing"].includes(findings.status) && !page.gated(findings.review)
                            primary: ["ready", "failed", "queued"].includes(findings.status)
                            enabled: page.busy === 0
                            text: findings.status === "queued" ? qsTr("Review now") : findings.status === "ready" ? qsTr("Review") : findings.status === "failed" ? qsTr("Try again") : qsTr("Review again")
                            onClicked: page.ask("retry", { key: findings.review.key }, findings.review.environment)
                        }

                        // The commit an approval vouches for, and a push since it was shown.
                        Text {
                            objectName: "codeReviewApproveCommit"
                            visible: findings.approvable
                            width: Math.min(implicitWidth, parent.width)
                            height: Math.max(approve.height, implicitHeight)
                            wrapMode: Text.Wrap
                            verticalAlignment: Text.AlignVCenter
                            textFormat: Text.PlainText
                            text: findings.pushed ? qsTr("Pushed since you opened it: now at %1, not %2").arg(findings.headSha.slice(0, 7)).arg(findings.seenSha.slice(0, 7)) : findings.retargeted ? qsTr("Retargeted since you opened it: now into %1, not %2").arg(findings.baseBranch).arg(findings.seenBase) : findings.seenBase ? qsTr("At commit %1 into %2").arg(findings.seenSha.slice(0, 7)).arg(findings.seenBase) : qsTr("At commit %1").arg(findings.seenSha.slice(0, 7))
                            color: findings.moved ? page.warningColor : page.muted
                            font.pixelSize: Theme.type.meta.size
                        }

                        // The user vouches for the commit shown, and only that one: a push
                        // needs another approval, and one while the page is open is taken
                        // in first rather than approved unseen.
                        ShellButton {
                            id: approve

                            objectName: "codeReviewApprove"
                            visible: findings.approvable
                            primary: true
                            enabled: page.busy === 0
                            text: findings.pushed ? qsTr("Show the new commit") : findings.retargeted ? qsTr("Show the new base") : qsTr("Approve and review")
                            onClicked: {
                                if (findings.moved) {
                                    findings.seenSha = findings.headSha;
                                    findings.seenBase = findings.baseBranch;
                                } else {
                                    page.ask("approve", { key: findings.review.key, headSha: findings.seenSha, baseBranch: findings.seenBase }, findings.review.environment);
                                }
                            }
                        }

                        // Any approval kept can be taken back, whichever commit it is of.
                        ShellButton {
                            objectName: "codeReviewUnapprove"
                            visible: findings.review !== null && (findings.review.untrusted ?? "").length > 0 && page.approvedHead(findings.review).length > 0 && !["running", "publishing"].includes(findings.status)
                            subtle: true
                            enabled: page.busy === 0
                            text: qsTr("Withdraw approval")
                            onClicked: page.ask("unapprove", { key: findings.review.key }, findings.review.environment)
                        }

                        ShellButton {
                            objectName: "codeReviewOpenThread"
                            visible: (findings.review?.threadId ?? "").length > 0
                            text: qsTr("Open thread")
                            onClicked: page.plugin.openThread(findings.review.threadId, findings.review.environment)
                        }

                        ShellButton {
                            objectName: "codeReviewOpenOnGitHub"
                            subtle: true
                            visible: (findings.review?.url ?? "").length > 0
                            text: qsTr("Open on GitHub")
                            onClicked: Shell.openWebLink(findings.review.url)
                        }

                        ShellButton {
                            objectName: "codeReviewDiscard"
                            subtle: true
                            visible: findings.review !== null && findings.status !== "running" && findings.status !== "publishing"
                            enabled: page.busy === 0
                            text: qsTr("Discard")
                            // The run shown, so a review run again since is not discarded.
                            onClicked: page.ask("discard", { key: findings.review.key, threadId: findings.review.threadId ?? null }, findings.review.environment)
                        }
                    }

                    Text {
                        objectName: "codeReviewProblem"
                        Layout.fillWidth: true
                        textFormat: Text.PlainText
                        visible: text.length > 0
                        text: findings.review ? page.note(findings.review) : ""
                        color: !findings.review?.elsewhere && (findings.status === "failed" || findings.review?.publishError) ? page.errorColor : page.muted
                        wrapMode: Text.Wrap
                        font.pixelSize: Theme.type.meta.size
                    }

                    // A check the machine kept the agent from running is the machine's
                    // to fix, not a finding: it is shown apart from the verdict.
                    Rectangle {
                        objectName: "codeReviewBlocked"
                        Layout.fillWidth: true
                        visible: (findings.review?.validation?.blocked ?? []).length > 0
                        implicitHeight: blockedText.implicitHeight + 16
                        radius: Math.min(Theme.radius, 8)
                        color: "transparent"
                        border.color: page.warningColor

                        Text {
                            id: blockedText

                            objectName: "codeReviewBlockedText"
                            // The agent's words, never markup.
                            textFormat: Text.PlainText
                            anchors.fill: parent
                            anchors.margins: 8
                            text: qsTr("The agent could not run these on the MC's machine. Fix them there and review again:") + "\n" + (findings.review?.validation?.blocked ?? []).map(entry => "• " + entry.check + ": " + entry.error).join("\n")
                            color: page.warningColor
                            wrapMode: Text.Wrap
                            font.pixelSize: Theme.type.meta.size
                        }
                    }

                    Text {
                        objectName: "codeReviewHeadline"
                        Layout.fillWidth: true
                        textFormat: Text.PlainText
                        visible: text.length > 0
                        text: findings.review?.headline ?? ""
                        color: page.foreground
                        wrapMode: Text.Wrap
                        font.pixelSize: Theme.type.body.size
                        font.weight: Font.DemiBold
                    }

                    // The findings are read once the review is picked: until then only what
                    // the list has of it is shown.
                    RowLayout {
                        Layout.fillWidth: true
                        visible: page.opening && !page.read && findings.version.length > 0
                        spacing: Theme.space.xs

                        StatusIcon {
                            name: "circle-dashed"
                            motion: "spin"
                            size: Theme.icon.sm
                            color: page.muted
                        }

                        Text {
                            objectName: "codeReviewReading"
                            Layout.fillWidth: true
                            text: qsTr("Reading the findings…")
                            color: page.muted
                            font.pixelSize: Theme.type.meta.size
                        }
                    }

                    // A review agent wrote this, from a pull request anyone can open: shown through the brick for untrusted
                    // Markdown (no HTML, no images loaded), and its links open only on the web.
                    Markdown {
                        objectName: "codeReviewSummary"
                        Layout.fillWidth: true
                        visible: (findings.review?.summary ?? "").length > 0
                        text: findings.review?.summary ?? ""
                        textColor: page.foreground
                        fontSize: Theme.type.body.size
                        webLinksOnly: true
                        onLinkActivated: link => Shell.openWebLink(link)
                    }

                    Repeater {
                        model: [
                            { name: "notRun", title: qsTr("Not run"), lines: (findings.review?.validation?.notRun ?? []).map(entry => entry.check + ": " + entry.reason) },
                            { name: "ran", title: qsTr("Ran"), lines: (findings.review?.validation?.ran ?? []).map(entry => entry.command + ": " + entry.result) }
                        ].filter(section => section.lines.length > 0)

                        delegate: Column {
                            id: section

                            required property var modelData

                            objectName: "codeReviewValidation:" + modelData.name
                            Layout.fillWidth: true
                            spacing: 4

                            Text {
                                textFormat: Text.PlainText
                                text: section.modelData.title
                                color: page.muted
                                font.pixelSize: Theme.type.caption.size
                                font.weight: Font.Medium
                                font.capitalization: Font.AllUppercase
                            }

                            Text {
                                objectName: "codeReviewValidationLines:" + section.modelData.name
                                textFormat: Text.PlainText
                                width: parent.width
                                text: section.modelData.lines.map(line => "• " + line).join("\n")
                                color: page.foreground
                                wrapMode: Text.Wrap
                                font.pixelSize: Theme.type.meta.size
                            }
                        }
                    }

                    Text {
                        visible: (findings.review?.comments ?? []).length > 0
                        Layout.fillWidth: true
                        wrapMode: Text.Wrap
                        textFormat: Text.PlainText
                        text: findings.open ? qsTr("Comments, posted on their lines when you publish") : qsTr("Comments")
                        color: page.muted
                        font.pixelSize: Theme.type.caption.size
                        font.weight: Font.Medium
                        font.capitalization: Font.AllUppercase
                    }

                    Repeater {
                        model: findings.review?.comments ?? []

                        delegate: Rectangle {
                            id: comment

                            required property var modelData
                            readonly property bool dismissed: modelData.dismissed === true

                            objectName: "codeReviewComment:" + modelData.id
                            Layout.fillWidth: true
                            implicitHeight: commentColumn.implicitHeight + 16
                            radius: Math.min(Theme.radius, 8)
                            color: Theme.palette.color("surfaceRaised", "#1f1f23")
                            border.color: page.border
                            opacity: dismissed ? 0.55 : 1

                            ColumnLayout {
                                id: commentColumn

                                anchors.left: parent.left
                                anchors.right: parent.right
                                anchors.top: parent.top
                                anchors.margins: 8
                                anchors.leftMargin: 12
                                spacing: 4

                                RowLayout {
                                    Layout.fillWidth: true
                                    spacing: 8

                                    Text {
                                        Layout.fillWidth: true
                                        textFormat: Text.PlainText
                                        text: comment.modelData.path + ":" + comment.modelData.line + (comment.modelData.side === "old" ? " " + qsTr("(removed)") : "") + page.severityText(comment.modelData.severity)
                                        color: page.muted
                                        elide: Text.ElideMiddle
                                        font.family: Theme.fontMono
                                        font.pixelSize: Theme.type.meta.size
                                        font.strikeout: comment.dismissed
                                    }

                                    ShellButton {
                                        objectName: "codeReviewDismiss"
                                        visible: findings.open
                                        subtle: true
                                        enabled: page.busy === 0
                                        text: comment.dismissed ? qsTr("Keep") : qsTr("Dismiss")
                                        onClicked: page.ask("dismiss", { key: findings.review.key, commentId: comment.modelData.id, dismissed: !comment.dismissed }, findings.review.environment)
                                    }
                                }

                                Markdown {
                                    objectName: "codeReviewCommentBody"
                                    Layout.fillWidth: true
                                    text: comment.modelData.body
                                    textColor: page.foreground
                                    fontSize: Theme.type.body.size
                                    webLinksOnly: true
                                    onLinkActivated: link => Shell.openWebLink(link)
                                }
                            }
                        }
                    }

                    // Findings on lines the diff does not show, posted in the summary
                    // rather than on their lines: each at its place, its words beneath.
                    Text {
                        visible: (findings.review?.general ?? []).length > 0
                        Layout.fillWidth: true
                        wrapMode: Text.Wrap
                        textFormat: Text.PlainText
                        text: qsTr("In the summary")
                        color: page.muted
                        font.pixelSize: Theme.type.caption.size
                        font.weight: Font.Medium
                        font.capitalization: Font.AllUppercase
                    }

                    Repeater {
                        model: findings.review?.general ?? []

                        delegate: Column {
                            id: general

                            required property var modelData
                            required property int index

                            objectName: "codeReviewGeneral:" + index
                            Layout.fillWidth: true
                            spacing: 4

                            Text {
                                objectName: "codeReviewGeneralPlace"
                                width: parent.width
                                textFormat: Text.PlainText
                                text: general.modelData.path + ":" + general.modelData.line + page.severityText(general.modelData.severity)
                                color: page.muted
                                elide: Text.ElideMiddle
                                font.family: Theme.fontMono
                                font.pixelSize: Theme.type.meta.size
                            }

                            Markdown {
                                objectName: "codeReviewGeneralBody"
                                width: parent.width
                                visible: (general.modelData.body ?? "").length > 0
                                text: general.modelData.body ?? ""
                                textColor: page.foreground
                                fontSize: Theme.type.body.size
                                webLinksOnly: true
                                onLinkActivated: link => Shell.openWebLink(link)
                            }
                        }
                    }
                }

                Text {
                    anchors.centerIn: parent
                    visible: page.review === null && page.reviews.length > 0
                    text: qsTr("Pick a review")
                    color: page.muted
                    font.pixelSize: Theme.type.body.size
                }
            }
        }
    }
}
