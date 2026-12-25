// Run from a hal-c2 checkout with Ljós, which reads the `.ljos` header (Qt's
// qmltestrunner does not):
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     plugins/planner/test/tst_PlannerNarrow.qml
import QtQuick
import QtQuick.Controls.Basic
import QtTest
import HalC2.Shell
import "../ui" as Parts

// hal-c2/hal-c2#3722: at the width of a phone or a side panel, at the normal and at
// twice the text size, nothing of the page or of a thread's header is cut at an edge.
Item {
    id: test

    readonly property var plan: ({
            today: "2026-12-22",
            items: [
                {
                    id: "a",
                    kind: "task",
                    title: "Rate limits for the public API",
                    status: "doing",
                    start: "2026-12-21",
                    due: "2026-12-30",
                    after: ["b"],
                    early: [],
                    labels: [],
                    issue: {
                        repository: "acme/api",
                        number: 7,
                        state: "open",
                        url: "https://example.com/7"
                    },
                    pullRequests: [
                        {
                            repository: "acme/api",
                            number: 8,
                            title: "Limit how often a client may ask",
                            state: "open",
                            url: "https://example.com/8"
                        }
                    ],
                    threads: ["t-1"],
                    feedback: [
                        {
                            id: "g1",
                            text: "The burst is too high for the smallest plan.",
                            by: "slack:dana"
                        }
                    ],
                    projectId: "p1",
                    progress: 40,
                    derivedProgress: 40
                },
                {
                    id: "b",
                    kind: "task",
                    title: "Schema",
                    status: "todo",
                    after: [],
                    early: [],
                    labels: [],
                    pullRequests: [],
                    threads: [],
                    projectId: "p1",
                    progress: 0,
                    derivedProgress: 0
                }
            ],
            views: [
                {
                    id: "v1",
                    name: "Timeline",
                    layout: "gantt",
                    filter: {},
                    fields: ["status", "owner", "due"]
                },
                {
                    id: "v2",
                    name: "This quarter's work",
                    layout: "board",
                    filter: {},
                    fields: ["status"]
                }
            ],
            actions: [
                {
                    id: "check",
                    label: "Validate progress",
                    scope: "plan"
                },
                {
                    id: "work",
                    label: "Start work",
                    scope: "item"
                }
            ],
            projects: [
                {
                    id: "p1",
                    title: "api",
                    repository: "acme/api"
                }
            ],
            updates: [
                {
                    health: "at-risk",
                    text: "The limits wait for the schema, which is two days late.",
                    at: "2026-12-22T09:00:00Z",
                    slack: {}
                }
            ],
            planFeedback: [
                {
                    id: "f1",
                    text: "The dates of the release do not leave room for a review.",
                    by: "slack:dana"
                }
            ],
            sync: {
                repositories: ["acme/api", "acme/web"],
                board: "acme/3",
                mode: "twoWay",
                checkedAt: "2026-12-22T09:00:00Z"
            }
        })

    readonly property var runs: ({
            runs: [
                {
                    id: "r1",
                    label: "Validate progress",
                    status: "proposed",
                    itemIds: ["a"],
                    threadId: "t-2",
                    health: "at-risk",
                    changes: [
                        {
                            id: "c1",
                            op: "update",
                            itemId: "a",
                            fields: {
                                due: "2027-01-04"
                            }
                        }
                    ]
                }
            ]
        })

    // The window is a phone's, for what floats over it; the page's own width is the loader's.
    width: 360
    height: 900

    QtObject {
        id: plugin

        property var environments: ["laptop"]
        property string environment: "laptop"
        property var watchers: ({})

        function watch(topic, callback, environment) {
            watchers[topic] = callback;
            return 1;
        }

        function unwatch(handle) {
        }

        function call(method, input, callback, environment) {
        }
    }

    Item {
        id: loader

        property Item item: null

        width: 1280
        height: 900
    }

    Component {
        id: page

        Parts.PlannerPage {
            anchors.fill: parent
        }
    }

    Component {
        id: header

        Parts.PlannerHeader {
            width: loader.width
        }
    }

    TestCase {
        name: "PlannerNarrow"
        when: windowShown

        function load(component, given) {
            plugin.watchers = {};
            if (loader.item !== null)
                loader.item.destroy();
            loader.item = component.createObject(loader, Object.assign({
                plugin: plugin
            }, given ?? {}));
            verify(loader.item !== null);
        }

        function openPage(data) {
            loader.width = data.width;
            Theme.fontScale = data.scale;
            load(page);
            tryVerify(() => plugin.watchers["plan"] !== undefined && plugin.watchers["runs"] !== undefined);
            plugin.watchers["plan"](test.plan);
            plugin.watchers["runs"](test.runs);
            tryVerify(() => find("plannerLayout") !== null);
            // Every part of the bar shows: the view is edited, so it can be saved.
            loader.item.edit({
                showBaseline: true
            });
            tryVerify(() => find("plannerViewSave").visible);
            waitForRendering(loader.item);
        }

        function find(name) {
            return findChild(loader.item, name);
        }

        function cleanup() {
            Theme.fontScale = 1;
            loader.width = 1280;
            loader.height = 900;
        }

        // What of `root` lies outside the page or has its words cut. The views
        // scroll sideways, so what they hold is reached that way.
        function cut(root) {
            const found = [];
            const walk = (item, control) => {
                if (!item.visible || item.objectName === "plannerViewArea")
                    return;
                const name = item.objectName || control;
                const words = item.text !== undefined && item.truncated === true;
                const left = item.mapToItem(loader.item, 0, 0).x;
                if (item.width > 0 && (left < -0.5 || left + item.width > loader.item.width + 0.5))
                    found.push(name + " from " + Math.round(left) + " to " + Math.round(left + item.width));
                else if (item.text !== undefined && item.implicitWidth > item.width + 0.5 && item.width < 80)
                    found.push(name + " has " + Math.round(item.width) + " px for \"" + item.text + "\"");
                else if (words && control.length > 0)
                    found.push(name + " cuts \"" + item.text + "\"");
                const inside = item.clicked !== undefined || item.activated !== undefined ? item.objectName || "a control" : control;
                for (const child of item.children)
                    walk(child, inside);
            };
            walk(root, "");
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

        // The least room anything under the bar is left, of its height.
        function room(name) {
            const item = find(name);
            return item !== null && item.visible ? item.height : 0;
        }

        function test_nothing_is_cut_data() {
            return widths();
        }

        function test_nothing_is_cut(data) {
            openPage(data);
            tryVerify(() => cut(loader.item).length === 0, 1000, cut(loader.item).join("; "));
            verify(find("plannerZoom:quarter").visible);
            verify(room("plannerViewArea") >= 240, "the view is " + room("plannerViewArea") + " high");
        }

        function test_a_task_and_the_runs_fit_data() {
            return widths();
        }

        // Where there is no room beside the view, a panel takes its place, the one opened
        // last in front, and closing it brings back what it covered.
        function test_a_task_and_the_runs_fit(data) {
            openPage(data);
            const beside = data.width >= 560 * data.scale;
            loader.item.select(loader.item.items[0]);
            tryVerify(() => room("plannerItem") >= 240);
            compare(find("plannerViewArea").visible, beside);
            tryVerify(() => cut(loader.item).length === 0, 1000, cut(loader.item).join("; "));

            find("plannerRunsToggle").clicked();
            loader.item.pickedRun = "laptop|r1";
            tryVerify(() => room("plannerRuns") >= 240);
            verify(!find("plannerItem").visible);
            tryVerify(() => cut(loader.item).length === 0, 1000, cut(loader.item).join("; "));

            find("plannerRunsToggle").clicked();
            tryVerify(() => find("plannerItem").visible);
            verify(!find("plannerRuns").visible);
            loader.item.select(null);
            tryVerify(() => find("plannerViewArea").visible && find("plannerZoom:quarter").visible);
            tryVerify(() => cut(loader.item).length === 0, 1000, cut(loader.item).join("; "));
        }

        // `count` tasks above the plan's own, so its rows take scrolling to.
        function addBefore(count) {
            const others = [];
            for (let n = 1; n <= count; n++)
                others.push(Object.assign({}, test.plan.items[1], {
                    id: "o" + n,
                    title: "Before " + n
                }));
            plugin.watchers["plan"](Object.assign({}, test.plan, {
                items: others.concat(test.plan.items)
            }));
        }

        function test_what_heads_the_rows_stays_as_they_scroll_data() {
            return [
                {
                    tag: "the timeline's dates",
                    layout: "gantt",
                    view: "plannerGantt",
                    head: "plannerDates"
                },
                {
                    tag: "the list's columns",
                    layout: "list",
                    view: "plannerList",
                    head: "plannerColumns"
                }
            ];
        }

        function test_what_heads_the_rows_stays_as_they_scroll(data) {
            openPage({
                width: 640,
                scale: 1
            });
            addBefore(40);
            loader.item.edit({
                layout: data.layout
            });
            tryVerify(() => find(data.view) !== null && find(data.view).contentHeight > find(data.view).height + 200);
            const view = find(data.view);
            for (const by of [0, 90, 200]) {
                view.contentY = view.originY + by;
                tryVerify(() => Math.abs(find(data.head).mapToItem(view, 0, 0).y) < 0.5, 1000, "scrolled by " + by + ", it is at " + find(data.head).mapToItem(view, 0, 0).y);
            }
        }

        function test_a_proposal_shows_on_the_timeline_above_its_run_data() {
            return widths().filter(row => row.width < 560 * row.scale);
        }

        // The bars a run proposes are seen before it is applied: a few rows of the
        // timeline stay above the run, moved to the first bar it would change.
        function test_a_proposal_shows_on_the_timeline_above_its_run(data) {
            openPage(data);
            addBefore(8);
            find("plannerRunsToggle").clicked();
            tryVerify(() => room("plannerRuns") >= 240);
            verify(!find("plannerViewArea").visible, "no run is picked yet");

            loader.item.pickedRun = "laptop|r1";
            tryVerify(() => find("plannerViewArea").visible);
            tryVerify(() => room("plannerRuns") >= 240);
            const seen = () => {
                const area = find("plannerViewArea");
                const ghost = findChild(area, "plannerGhost:Rate limits for the public API");
                if (ghost === null || !ghost.visible)
                    return "no bar is proposed";
                const end = ghost.mapToItem(area, ghost.width, ghost.height);
                const top = ghost.mapToItem(area, 0, 0).y;
                return end.x > 220 && end.x <= area.width && top >= 28 && end.y <= area.height ? "" : "the bar ends at " + Math.round(end.x) + ", " + Math.round(end.y) + " of " + area.width + " x " + area.height;
            };
            tryVerify(() => seen() === "", 1000, seen());
            const area = find("plannerViewArea");
            tryVerify(() => Math.abs(find("plannerDates").mapToItem(area, 0, 0).y) < 0.5);
            verify(area.mapToItem(loader.item, 0, area.height).y <= find("plannerRuns").mapToItem(loader.item, 0, 0).y);
            tryVerify(() => cut(loader.item).length === 0, 1000, cut(loader.item).join("; "));

            find("plannerRunsToggle").clicked();
            tryVerify(() => room("plannerViewArea") >= 240 && find("plannerZoom:quarter").visible);
        }

        function test_what_the_page_asks_fits_data() {
            return widths().filter(row => row.width === test.width);
        }

        // Naming a view and posting an update float over the window, which is a phone's.
        function test_what_the_page_asks_fits(data) {
            openPage(data);
            for (const asked of [
                {
                    button: "plannerNewView",
                    holds: ["plannerViewName", "plannerViewNameSave"]
                },
                {
                    button: "plannerPostUpdate",
                    holds: ["plannerUpdateHealth:on-track", "plannerUpdateHealth:off-track", "plannerUpdateText", "plannerUpdatePost"]
                }
            ]) {
                find(asked.button).clicked();
                for (const name of asked.holds) {
                    tryVerify(() => find(name)?.visible === true, 1000, name + " is not shown");
                    const inside = () => {
                        const item = find(name);
                        const left = item.mapToItem(null, 0, 0).x;
                        return left >= 16 && left + item.width <= data.width - 16;
                    };
                    tryVerify(inside, 1000, name + " is cut");
                }
            }
        }

        function test_a_long_view_name_stays_on_the_page() {
            const name = "Everything the platform team still owes the release of the first quarter";
            openPage({
                width: 360,
                scale: 1
            });
            plugin.watchers["plan"](Object.assign({}, test.plan, {
                views: [Object.assign({}, test.plan.views[0], {
                        name: name
                    })]
            }));
            tryVerify(() => find("plannerView:" + name) !== null);
            const tab = find("plannerView:" + name);
            tryVerify(() => tab.width > 0 && tab.mapToItem(loader.item, tab.width, 0).x <= 360);
        }

        function test_picking_a_view_shows_it() {
            openPage({
                width: 420,
                scale: 1
            });
            loader.item.select(loader.item.items[0]);
            tryVerify(() => !find("plannerViewArea").visible);
            find("plannerView:This quarter's work").clicked();
            tryVerify(() => find("plannerViewArea").visible);
            compare(loader.item.working.layout, "board");
        }

        // With room for all of it, the page is as it was: the buttons beside the views,
        // and the task and the runs beside the timeline.
        function test_a_wide_page_keeps_everything_side_by_side() {
            openPage({
                width: 1280,
                scale: 1
            });
            const top = name => find(name).mapToItem(loader.item, 0, 0).y;
            compare(top("plannerAddTask"), top("plannerView:Timeline"));
            compare(Math.round(find("plannerRunsToggle").mapToItem(loader.item, find("plannerRunsToggle").width, 0).x), 1280 - 16);
            loader.item.select(loader.item.items[0]);
            find("plannerRunsToggle").clicked();
            tryVerify(() => find("plannerRuns").visible);
            verify(find("plannerItem").visible);
            verify(find("plannerViewArea").visible);
            compare(find("plannerItem").width, 340);
            compare(find("plannerRuns").width, 360);
        }

        function test_a_short_window_scrolls_to_the_view() {
            loader.height = 480;
            openPage({
                width: 640,
                scale: 2
            });
            verify(room("plannerViewArea") >= 240, "the view is " + room("plannerViewArea") + " high");
        }

        function test_a_panels_scrollbar_takes_the_pointer_data() {
            return [
                {
                    tag: "a page that fits",
                    height: 700,
                    scrolls: false
                },
                {
                    tag: "a page that scrolls",
                    height: 420,
                    scrolls: true
                }
            ];
        }

        // The page scrolls beside a panel, not over the panel's bar.
        function test_a_panels_scrollbar_takes_the_pointer(data) {
            loader.height = data.height;
            // As wide as the window: a press past its edge reaches nothing.
            openPage({
                width: test.width,
                scale: 1
            });
            loader.item.select(loader.item.items[0]);
            const panel = find("plannerItem");
            tryVerify(() => panel.visible);
            let page = panel.parent;
            while (page.interactive === undefined)
                page = page.parent;
            compare(page.interactive, data.scrolls);
            page.contentY = page.contentHeight - page.height;
            const bar = panel.ScrollBar.vertical;
            tryVerify(() => bar.size < 1, 1000, "the panel does not scroll");
            const y = panel.height - 12;
            mousePress(panel, panel.width - bar.width / 2, y);
            verify(bar.pressed, "the panel's bar does not take the pointer");
            mouseRelease(panel, panel.width - bar.width / 2, y);
            compare(page.ScrollBar.vertical.visible, data.scrolls);
        }

        function test_the_header_of_a_thread_fits_data() {
            return widths();
        }

        function test_the_header_of_a_thread_fits(data) {
            loader.width = data.width;
            Theme.fontScale = data.scale;
            load(header, {
                thread: {
                    id: "t-1",
                    environmentId: "laptop"
                }
            });
            for (const run of [
                {
                    runId: "r1",
                    kind: "work",
                    itemId: "a",
                    items: ["Rate limits for the public API"],
                    status: "running"
                },
                {
                    runId: "r2",
                    kind: "action",
                    label: "Validate progress",
                    items: ["Rate limits for the public API"],
                    status: "proposed",
                    changes: 3
                }
            ]) {
                plugin.watchers["threads"]({
                    "t-1": run
                });
                if (run.kind === "work") {
                    tryVerify(() => plugin.watchers["plan"] !== undefined);
                    plugin.watchers["plan"](test.plan);
                    tryVerify(() => find("plannerHeaderTask").visible);
                } else {
                    tryVerify(() => find("plannerHeaderApply").visible);
                }
                tryVerify(() => cut(loader.item).length === 0, 1000, cut(loader.item).join("; "));
                const title = find("plannerHeaderTitle");
                verify(!title.truncated, "the title is cut to " + title.width + " px");
                verify(!find("plannerHeaderStatus").truncated, "the status is cut");
            }
        }
    }
}
