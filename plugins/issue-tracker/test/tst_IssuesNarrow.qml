// Run from a hal-c2 checkout with Ljós:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     plugins/issue-tracker/test/tst_IssuesNarrow.qml
import QtQuick
import QtQuick.Controls.Basic
import QtTest
import HalC2.Shell
import "../ui" as Parts

// hal-c2/hal-c2#3906: at the width of a phone or a side panel, at the normal and at
// twice the text size, nothing of the page is cut at an edge.
Item {
    id: test

    // The page has a `plugin` of its own, which hides the id below.
    readonly property QtObject host: plugin

    readonly property string body: "Every client may ask as often as it likes, and one of them does."
    // What the page reads of an issue it opens.
    property string description: body

    function issue(number, title, more) {
        return Object.assign({
            key: "acme/api#" + number,
            repository: "acme/api",
            number: number,
            title: title,
            state: "open",
            url: "https://example.com/" + number,
            author: "dana",
            assignees: ["octocat"],
            labels: ["backend", "priority: high"],
            milestone: "Autumn",
            createdAt: "2026-10-01T00:00:00Z",
            updatedAt: "2026-10-20T00:00:00Z",
            blockedBy: [],
            pullRequests: [
                {
                    repository: "acme/api",
                    number: 12,
                    state: "open"
                }
            ],
            subIssues: {
                total: 3,
                completed: 1
            }
        }, more ?? {});
    }

    function run(id, status, more) {
        return Object.assign({
            id: id,
            action: "followUp",
            repository: "acme/api",
            number: 7,
            threadId: "t-" + id,
            status: status,
            createdAt: 2,
            title: "Follow up on acme/api#7",
            summary: "The body never says which limits, or what a client is told when it meets one.",
            error: null,
            report: {
                items: [
                    {
                        repository: "acme/api",
                        number: 7,
                        labels: ["backend"],
                        reason: "Nothing says who the limits are for.",
                        comment: "Which limits, and per what?"
                    }
                ]
            }
        }, more ?? {});
    }

    readonly property var tracker: ({
            repositories: [
                {
                    repository: "acme/api",
                    project: "api",
                    truncated: false
                },
                {
                    repository: "acme/web",
                    project: "web",
                    truncated: false
                }
            ],
            issues: [issue(7, "Limit how often a client may ask"), issue(9, "A test of the limiter fails now and then"), issue(3, "The page is slow", {
                    key: "acme/web#3",
                    repository: "acme/web"
                })],
            runs: [run("proposed", "proposed"), run("running", "running", {
                    report: null
                }), run("applying", "applying"), run("done", "done"), run("failed", "failed", {
                    error: "GitHub refused the comment."
                })],
            threads: {
                "implement:acme/api#7": {
                    threadId: "t-impl",
                    startedAt: 1,
                    status: "interrupted"
                }
            },
            checkedAt: "2026-10-20T00:00:00Z",
            looking: false,
            problem: "acme/web could not be read: GitHub asks to wait a while."
        })

    width: 1280
    height: 900

    QtObject {
        id: plugin

        property var environments: ["local"]
        property var watchers: ({})

        function watch(topic, callback, environment) {
            watchers[environment] = callback;
            return environment;
        }

        function unwatch(handle) {
        }

        function call(method, input, callback, environment) {
            callback(method === "issue" ? Object.assign({}, test.tracker.issues.find(each => each.number === input.number) ?? test.issue(input.number, ""), {
                body: test.description
            }) : null, null);
        }
    }

    Loader {
        id: loader

        width: 1280
        height: 900
        active: false
        sourceComponent: Parts.IssuesPage {
            plugin: test.host
        }
    }

    TestCase {
        name: "IssuesNarrow"
        when: windowShown

        function find(name) {
            return findChild(loader.item, name);
        }

        // Opens the page at `data`'s width and text size with `tracker`.
        function openPage(data, tracker) {
            loader.width = data.width;
            Theme.fontScale = data.scale;
            plugin.watchers = {};
            loader.active = false;
            loader.active = true;
            tryVerify(() => loader.status === Loader.Ready && plugin.watchers.local !== undefined);
            plugin.watchers.local(tracker);
            waitForRendering(loader.item);
        }

        function cleanup() {
            plugin.environments = ["local"];
            Theme.fontScale = 1;
            loader.width = 1280;
            loader.height = 900;
            test.description = test.body;
        }

        // What of the page lies outside it, or is a control with its words cut. A row
        // of the list opens the issue in full, so its words may be cut.
        function cut() {
            const found = [];
            const walk = (item, control) => {
                if (!item.visible)
                    return;
                const name = item.objectName || control;
                const left = item.mapToItem(loader.item, 0, 0).x;
                if (item.width > 0 && (left < -0.5 || left + item.width > loader.item.width + 0.5))
                    found.push(name + " from " + Math.round(left) + " to " + Math.round(left + item.width));
                else if (item.text !== undefined && item.implicitWidth > item.width + 0.5 && item.width < 80)
                    found.push(name + " has " + Math.round(item.width) + " px for \"" + item.text + "\"");
                else if (item.truncated === true && !name.startsWith("issueTracker:"))
                    found.push(name + " cuts \"" + item.text + "\"");
                const inside = item.clicked !== undefined || item.activated !== undefined ? name || "a control" : control;
                for (const child of item.children)
                    walk(child, inside);
            };
            walk(loader.item, "");
            return found;
        }

        function widths() {
            const rows = [];
            for (const scale of [1, 2])
                for (const width of [360, 420, 480, 640])
                    rows.push({
                        tag: width + " px, text x" + scale,
                        width: width,
                        scale: scale
                    });
            return rows;
        }

        function test_nothing_of_the_issues_is_cut_data() {
            return widths();
        }

        function test_nothing_of_the_issues_is_cut(data) {
            // Several machines and repositories: each has a picker in the bar.
            for (const environments of [["local"], ["local", "a-machine-elsewhere"]]) {
                plugin.environments = environments;
                openPage(data, test.tracker);
                tryVerify(() => find("issueTrackerImplement").visible);
                tryVerify(() => cut().length === 0, 1000, cut().join("; "));
                // The issue is under the list where there is no room beside it.
                const beside = data.width >= 560 * data.scale;
                const list = find("issueTrackerList");
                const detail = find("issueTrackerDetail");
                compare(detail.mapToItem(loader.item, 0, 0).y > list.mapToItem(loader.item, 0, 0).y + list.height - 1, !beside);
                verify(list.height >= 60, "the list is " + list.height + " high");
                verify(detail.height >= 200, "the issue is " + detail.height + " high");
            }
        }

        function test_nothing_of_the_proposals_is_cut_data() {
            return widths();
        }

        function test_nothing_of_the_proposals_is_cut(data) {
            openPage(data, test.tracker);
            find("issueTrackerProposals").clicked();
            tryVerify(() => find("issueTrackerApply:proposed") !== null && find("issueTrackerApply:proposed").visible);
            tryVerify(() => cut().length === 0, 1000, cut().join("; "));
        }

        function test_an_empty_list_says_why_in_full_data() {
            return widths();
        }

        function test_an_empty_list_says_why_in_full(data) {
            openPage(data, Object.assign({}, test.tracker, {
                issues: []
            }));
            const why = find("issueTrackerListEmpty");
            tryVerify(() => why.visible);
            tryVerify(() => cut().length === 0, 1000, cut().join("; "));
            tryVerify(() => why.y >= 0 && why.height <= find("issueTrackerList").height, 1000, "the list is " + find("issueTrackerList").height + " high for " + why.height);
        }

        function test_a_short_window_scrolls_to_the_issue() {
            loader.height = 480;
            openPage({
                width: 640,
                scale: 2
            }, test.tracker);
            verify(find("issueTrackerList").height >= 60, "the list is " + find("issueTrackerList").height + " high");
            verify(find("issueTrackerDetail").height >= 200, "the issue is " + find("issueTrackerDetail").height + " high");
        }

        function test_each_scrollbar_takes_the_pointer_data() {
            return [
                {
                    tag: "a wide page",
                    width: 1280,
                    height: 700,
                    scrolls: false
                },
                {
                    tag: "a narrow page that fits",
                    width: 412,
                    height: 1100,
                    scrolls: false
                },
                {
                    tag: "a narrow page that scrolls",
                    width: 412,
                    height: 480,
                    scrolls: true
                }
            ];
        }

        // The page scrolls beside the lists and the issue, not over their bars.
        function test_each_scrollbar_takes_the_pointer(data) {
            loader.height = data.height;
            test.description = "The limiter counts each client. ".repeat(400);
            const issues = [];
            const runs = [];
            for (let i = 0; i < 40; i++) {
                issues.push(test.issue(100 + i, "Limit how often a client may ask"));
                runs.push(test.run("run" + i, "proposed"));
            }
            openPage({
                width: data.width,
                scale: 1
            }, Object.assign({}, test.tracker, {
                issues: issues,
                runs: runs
            }));
            let page = find("issueTrackerList").parent;
            while (page.interactive === undefined)
                page = page.parent;
            compare(page.interactive, data.scrolls);
            page.contentY = page.contentHeight - page.height;
            for (const name of ["issueTrackerList", "issueTrackerDetail", "issueTrackerRuns"]) {
                if (name === "issueTrackerRuns")
                    find("issueTrackerProposals").clicked();
                const area = find(name);
                const bar = area.ScrollBar.vertical;
                tryVerify(() => area.visible && bar.size < 1, 1000, name + " does not scroll");
                const y = area.height - 12;
                mousePress(area, area.width - bar.width / 2, y);
                verify(bar.pressed, "the bar of " + name + " does not take the pointer");
                mouseRelease(area, area.width - bar.width / 2, y);
            }
            const bar = page.ScrollBar.vertical;
            compare(bar.visible, data.scrolls);
            if (data.scrolls) {
                mousePress(page, page.width - bar.width / 2, page.height / 2);
                verify(bar.pressed, "the page's bar does not take the pointer");
                mouseRelease(page, page.width - bar.width / 2, page.height / 2);
            }
        }

        // With room for all of it, the page is as it was: the controls beside what is
        // followed, and the issue beside a list of at most 400.
        function test_a_wide_page_keeps_everything_side_by_side() {
            openPage({
                width: 1280,
                scale: 1
            }, test.tracker);
            const prioritise = find("issueTrackerPrioritise");
            compare(Math.round(prioritise.mapToItem(loader.item, prioritise.width, 0).x), 1280 - 16);
            const following = find("issueTrackerFollowing");
            verify(following.mapToItem(loader.item, 0, 0).y < prioritise.mapToItem(loader.item, 0, prioritise.height).y);
            compare(find("issueTrackerList").width, 400);
            compare(Math.round(find("issueTrackerDetail").mapToItem(loader.item, 0, 0).x), 401);
        }

        // At most text sizes a picker's width has a fraction. The controls still get
        // room for all of them: the last one does not fall to a second row.
        function test_the_controls_of_a_wide_page_stay_on_one_row_at_every_text_size() {
            plugin.environments = ["local", "a-machine-elsewhere"];
            openPage({
                width: 1900,
                scale: 1
            }, test.tracker);
            const wrapped = [];
            for (let step = 0; step < 60; step++) {
                Theme.fontScale = 1 + step * 0.0113;
                wait(1);
                if (find("issueTrackerPrioritise").y !== 0)
                    wrapped.push(Theme.fontScale.toFixed(4));
            }
            compare(wrapped.join(", "), "");
        }
    }
}
