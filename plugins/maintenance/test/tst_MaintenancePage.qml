// Run from a hal-c2 checkout, with QT_QPA_PLATFORM=offscreen:
//   qmltestrunner -import apps/desktop/shell/tests/imports -import packages/qml \
//     -input <this plugin>/test/tst_MaintenancePage.qml
import QtQuick
import QtTest
import HalC2.Shell
import "../ui" as Parts

// A TestCase is never visible, so what it clicks lives beside it.
Item {
    id: test

    // The page has a `plugin` of its own, which hides the id below.
    readonly property QtObject host: plugin

    width: 900
    height: 700

    function run(id, status, extra) {
        return Object.assign({
            id: id,
            repository: "acme/api",
            trigger: "manual",
            mode: "fix",
            categories: ["deps", "docs-drift"],
            date: "2026-11-02",
            threadId: "t-" + id,
            status: status,
            branch: "maintenance/2026-11-02",
            base: "main",
            createdAt: 1,
            report: null,
            prUrl: null,
            error: null,
            publishError: null
        }, extra ?? {});
    }

    readonly property var maintenance: ({
            repositories: [
                {
                    repository: "acme/api",
                    project: "api",
                    nextRunAt: Date.UTC(2026, 10, 9, 6, 0),
                    lastRunAt: null
                },
                {
                    repository: "acme/web",
                    project: null,
                    nextRunAt: null,
                    lastRunAt: null
                }
            ],
            runs: [run("old", "done", {
                    createdAt: 1,
                    report: {
                        summary: "Nothing needed doing.",
                        categories: [
                            {
                                category: "deps"
                            },
                            {
                                category: "docs-drift"
                            }
                        ]
                    }
                }), run("new", "waiting", {
                    createdAt: 2,
                    report: {
                        summary: "Bumped lodash; react 19 needs a human.",
                        categories: [
                            {
                                category: "deps",
                                applied: [
                                    {
                                        title: "chore(deps): bump lodash"
                                    }
                                ],
                                deferred: [
                                    {
                                        item: "react 18 › 19",
                                        reason: "major bump",
                                        command: "npm install react@19"
                                    }
                                ]
                            },
                            {
                                category: "docs-drift"
                            }
                        ]
                    }
                })],
            schedule: "weekly",
            publishing: "draft"
        })

    // The plugin object a page gets, with the MC part faked: `maintenance` is
    // what it publishes, each call is recorded and answered with `refusal`, and
    // each thread opened is recorded.
    QtObject {
        id: plugin

        property var environments: ["local"]
        property var watchers: ({})
        property var calls: []
        property string refusal: ""
        property var opened: []

        function watch(topic, callback, environment) {
            watchers[environment + "/" + topic] = callback;
            return environment + "/" + topic;
        }

        function unwatch(handle) {
        }

        function call(method, input, callback, environment) {
            calls = calls.concat([
                {
                    method: method,
                    input: input
                }
            ]);
            callback(null, refusal || null);
        }

        function openThread(threadId, environment) {
            opened = opened.concat([environment + "/" + threadId]);
        }

        function publish(value) {
            watchers["local/maintenance"](value);
        }
    }

    Loader {
        id: loader

        width: test.width
        height: test.height

        active: false
        sourceComponent: Parts.MaintenancePage {
            plugin: test.host
        }
    }

    TestCase {
        name: "MaintenancePage"
        when: windowShown

        function find(name) {
            return findChild(loader.item, name);
        }

        function init() {
            plugin.watchers = {};
            plugin.calls = [];
            plugin.opened = [];
            plugin.refusal = "";
            loader.active = false;
            loader.active = true;
            tryVerify(() => loader.status === Loader.Ready && plugin.watchers["local/maintenance"] !== undefined);
            plugin.publish(test.maintenance);
            // The rows are laid out before anything is clicked.
            waitForRendering(loader.item);
        }

        function test_runs_are_listed_newest_first() {
            compare(loader.item.runs.map(each => each.id), ["new", "old"]);
        }

        function test_a_repository_without_a_project_says_so() {
            verify(find("maintenanceNext:acme/web").text.indexOf("no project has it as its remote") >= 0);
            verify(find("maintenanceNext:acme/api").text.indexOf("next run") >= 0);
        }

        function test_a_custom_schedule_without_next_run_does_not_say_runs_when_you_ask() {
            plugin.publish(Object.assign({}, test.maintenance, {
                repositories: [
                    {
                        repository: "acme/api",
                        project: "api",
                        nextRunAt: null,
                        lastRunAt: null
                    }
                ],
                schedule: {
                    schedule: "custom",
                    node: {
                        runAt: "2020-01-01T00:00:00Z"
                    }
                }
            }));
            waitForRendering(loader.item);
            const label = find("maintenanceNext:acme/api").text;
            verify(label.indexOf("custom flow schedule") >= 0, label);
            verify(label.indexOf("runs when you ask") < 0, label);
        }

        function test_a_waiting_run_holds_its_repository() {
            verify(!find("maintenanceRunNow:acme/api").enabled);
            verify(find("maintenanceRunNow:acme/web").enabled);
            mouseClick(find("maintenanceRunNow:acme/web"));
            compare(plugin.calls, [
                {
                    method: "run",
                    input: {
                        repository: "acme/web"
                    }
                }
            ]);
        }

        function test_a_waiting_run_shows_its_report_and_opens_its_pull_request() {
            compare(find("maintenanceSummary:new").text, "Bumped lodash; react 19 needs a human.");
            compare(find("maintenanceCategories:new").text, "Dependencies: 1 applied, 1 deferred\nDocs drift: nothing to do");
            mouseClick(find("maintenancePublish:new"));
            compare(plugin.calls, [
                {
                    method: "publish",
                    input: {
                        runId: "new"
                    }
                }
            ]);
        }

        function test_a_run_opens_its_thread() {
            mouseClick(find("maintenanceThread:new"));
            compare(plugin.opened, ["local/t-new"]);
        }

        function test_a_running_run_can_be_cancelled_but_not_dismissed() {
            plugin.publish(Object.assign({}, test.maintenance, {
                runs: [test.run("going", "running")]
            }));
            verify(find("maintenanceCancel:going").visible);
            verify(!find("maintenanceDismiss:going").visible);
            verify(!find("maintenanceRerun:going").visible);
            mouseClick(find("maintenanceCancel:going"));
            compare(plugin.calls, [
                {
                    method: "cancel",
                    input: {
                        runId: "going"
                    }
                }
            ]);
        }

        function test_an_ended_run_is_dismissed_or_run_again() {
            plugin.publish(Object.assign({}, test.maintenance, {
                runs: [test.run("old", "done")]
            }));
            mouseClick(find("maintenanceRerun:old"));
            mouseClick(find("maintenanceDismiss:old"));
            compare(plugin.calls, [
                {
                    method: "run",
                    input: {
                        repository: "acme/api"
                    }
                },
                {
                    method: "dismiss",
                    input: {
                        runId: "old"
                    }
                }
            ]);
        }

        function test_a_skipped_run_names_the_open_pull_request() {
            plugin.publish(Object.assign({}, test.maintenance, {
                runs: [test.run("skip", "skipped", {
                        prUrl: "https://github.com/acme/api/pull/12",
                        error: "https://github.com/acme/api/pull/12 (maintenance/2026-10-26) is still open. Merge or close it first."
                    })]
            }));
            verify(find("maintenanceOpenPullRequest:skip").visible);
            verify(!find("maintenanceThread:skip").visible);
            verify(find("maintenanceRunProblem:skip").text.indexOf("is still open") >= 0);
        }

        function test_a_refusal_shows() {
            plugin.refusal = "acme/web has a maintenance run going already.";
            mouseClick(find("maintenanceRunNow:acme/web"));
            compare(find("maintenanceProblem").text, plugin.refusal);
        }

        // What of the page lies outside it, has its words cut, or is written over what
        // is beside it.
        function cut() {
            const found = [];
            const walk = (item, control) => {
                if (!item.visible)
                    return;
                const name = item.objectName || control;
                const left = item.mapToItem(loader.item, 0, 0).x;
                if (item.width > 0 && (left < -0.5 || left + item.width > loader.item.width + 0.5))
                    found.push(name + " from " + Math.round(left) + " to " + Math.round(left + item.width));
                else if (item.truncated !== undefined && item.text.length > 0 && (item.truncated || item.contentWidth > item.width + 1))
                    found.push(name + " has " + Math.round(item.width) + " px for \"" + item.text + "\"");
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

        function cleanup() {
            Theme.fontScale = 1;
            loader.width = test.width;
            plugin.environments = ["local"];
        }

        // hal-c2/hal-c2#3906: at the width of a phone or a side panel, at the normal and
        // at twice the text size, nothing of the page is cut at an edge.
        function test_nothing_is_cut_in_a_narrow_window_data() {
            return widths();
        }

        function test_nothing_is_cut_in_a_narrow_window(data) {
            loader.width = data.width;
            Theme.fontScale = data.scale;
            const runs = {
                runs: [test.run("waiting", "waiting", {
                        prUrl: "https://example.com/1"
                    }), test.run("running", "running"), test.run("failed", "failed", {
                        error: "The agent ended without a report."
                    })]
            };
            for (const environments of [["local"], ["local", "a-machine-elsewhere"]]) {
                plugin.environments = environments;
                for (const value of [test.maintenance, Object.assign({}, test.maintenance, runs)]) {
                    plugin.publish(value);
                    waitForRendering(loader.item);
                    tryVerify(() => cut().length === 0, 1000, cut().join("; "));
                }
            }
        }

        // With room beside it, a run's buttons stay on the line of its name.
        function test_a_wide_page_keeps_a_runs_buttons_beside_its_name() {
            const button = find("maintenanceDismiss:new");
            compare(Math.round(button.mapToItem(loader.item, button.width, 0).x), loader.item.width - 16);
            verify(button.mapToItem(loader.item, 0, button.height).y <= find("maintenanceStatus:new").mapToItem(loader.item, 0, 0).y);
            compare(button.mapToItem(loader.item, 0, 0).y, find("maintenancePublish:new").mapToItem(loader.item, 0, 0).y);
        }
    }
}
