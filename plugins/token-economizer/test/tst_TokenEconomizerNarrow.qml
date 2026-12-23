// Run from a hal-c2 checkout with Ljós:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     plugins/token-economizer/test/tst_TokenEconomizerNarrow.qml
import QtQuick
import QtTest
import HalC2.Shell
import "../ui" as Parts

Item {
    id: test

    // The page has a `plugin` of its own, which hides the id below.
    readonly property QtObject host: plugin

    function tool(state, unused) {
        return {
            state: state,
            unusedSessions: unused,
            unusedPrompts: unused * 3,
            loadedSessions: unused
        };
    }

    function skills(projectId, more) {
        return Object.assign({
            projectId: projectId,
            history: {
                state: "running",
                threads: 5,
                threadsRead: 3,
                turns: 9,
                skipped: {
                    "older than 30 days": 2
                }
            },
            skills: [
                {
                    id: "pytest-as-module",
                    claim: "Run the tests with `python -m pytest`; `pytest` is not on PATH.",
                    state: "ACTIVE",
                    staged: true,
                    source: "envfacts",
                    evidence: {
                        confirms: 4,
                        contradicts: 1,
                        firingRate: 0.75
                    }
                }
            ],
            dropped: ["npm-needs-a-login"],
            held: null
        }, more ?? {});
    }

    property var listed: [skills("api"), skills("web")]
    readonly property var loopGuard: ({
            mode: "nudge",
            watching: 2,
            nudges: 1,
            aborts: 1,
            recent: [
                {
                    runId: "r1",
                    threadId: "t-1",
                    at: "2026-12-01T10:00:00Z",
                    action: "stop",
                    reason: "the same command failed eight times"
                }
            ]
        })
    readonly property var toolPrune: ({
            mode: "propose",
            unreadable: ["codex"],
            projects: [
                {
                    projectId: "api",
                    provider: "claudeAgent",
                    off: ["CronCreate"],
                    proposed: ["NotebookEdit"],
                    kept: ["WebFetch"],
                    pending: ["CronDelete"],
                    sessions: 6,
                    tools: {
                        "CronCreate": tool("off", 5),
                        "NotebookEdit": tool("proposed", 12),
                        "WebFetch": tool("kept", 3)
                    },
                    unresolved: ["t-partial"],
                    away: ["t-elsewhere"]
                }
            ]
        })

    width: 1280
    height: 1600

    // The plugin object a page gets, with the MC part faked: each call answers what
    // the page shows, or `refusal`.
    QtObject {
        id: plugin

        property var environments: ["local"]
        property string refusal: ""

        function watch(topic, callback, environment) {
            return environment + "/" + topic;
        }

        function unwatch(handle) {
        }

        function call(method, input, callback, environment) {
            switch (method) {
            case "status":
                return callback(test.loopGuard, null);
            case "toolPrune":
                return callback(test.toolPrune, null);
            case "microSkills":
                return callback({
                    mode: "envfacts",
                    projects: test.listed
                }, null);
            default:
                return callback(null, plugin.refusal || null);
            }
        }

        function openThread(threadId, environment) {
        }
    }

    Loader {
        id: loader

        width: test.width
        height: test.height
        active: false
        sourceComponent: Parts.TokenEconomizerPage {
            plugin: test.host
        }
    }

    TestCase {
        name: "TokenEconomizerNarrow"
        when: windowShown

        function find(name) {
            return findChild(loader.item, name);
        }

        function init() {
            loader.active = false;
            loader.active = true;
            tryVerify(() => loader.status === Loader.Ready && find("tokenEconomizerFact:pytest-as-module") !== null);
            waitForRendering(loader.item);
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
            test.listed = [test.skills("api"), test.skills("web")];
        }

        // hal-c2/hal-c2#3906: at the width of a phone or a side panel, at the normal and
        // at twice the text size, nothing of the page is cut at an edge.
        function test_nothing_is_cut_in_a_narrow_window_data() {
            return widths();
        }

        function test_nothing_is_cut_in_a_narrow_window(data) {
            loader.width = data.width;
            Theme.fontScale = data.scale;
            for (const environments of [["local"], ["local", "a-machine-elsewhere"]]) {
                plugin.environments = environments;
                waitForRendering(loader.item);
                tryVerify(() => cut().length === 0, 1000, cut().join("; "));
            }
            // A project whose file does not read says so, with the file.
            test.listed = [test.skills("api", {
                    held: "the file is not JSON.",
                    file: "/home/dana/.local/share/hal-c2/plugins/token-economizer/micro-skills/api.json"
                })];
            loader.active = false;
            loader.active = true;
            tryVerify(() => find("tokenEconomizerHeld") !== null && find("tokenEconomizerHeld").visible);
            tryVerify(() => cut().length === 0, 1000, cut().join("; "));
        }

        // With room beside it, a project's buttons stay on the line of its name.
        function test_a_wide_page_keeps_a_projects_buttons_beside_its_name() {
            const button = find("tokenEconomizerRestoreAll:api:claudeAgent");
            compare(Math.round(button.mapToItem(loader.item, button.width, 0).x), loader.item.width - 16);
            verify(button.mapToItem(find("tokenEconomizerPrune:api:claudeAgent"), 0, 0).y < button.height);
        }
    }
}
