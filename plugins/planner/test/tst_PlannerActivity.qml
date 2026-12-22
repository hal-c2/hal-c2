// Run from a hal-c2 checkout with Ljós, which reads the `.ljos` header (Qt's
// qmltestrunner does not):
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     <this plugin>/test/tst_PlannerActivity.qml
import QtQuick
import QtTest
import "../ui" as Parts

// What the planner shows while something is under way, and sorting its list from the
// keyboard, against a faked plan and calls answered when a test says so.
Item {
    id: test

    width: 1100
    height: 700

    readonly property var plan: ({
            today: "2026-12-22",
            items: [
                {
                    id: "a",
                    kind: "task",
                    title: "API",
                    status: "doing",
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
                    name: "All tasks",
                    layout: "list",
                    filter: {},
                    fields: ["status", "owner", "due"]
                }
            ],
            actions: [],
            projects: [
                {
                    id: "p1",
                    title: "api",
                    repository: "acme/api"
                }
            ],
            updates: [],
            planFeedback: [],
            sync: {
                repositories: ["acme/api"],
                board: "",
                mode: "import"
            }
        })

    QtObject {
        id: plugin

        property var environments: ["laptop"]
        property string environment: "laptop"
        property var watchers: ({})
        // Calls not yet answered, by method.
        property var waiting: ({})

        function watch(topic, callback, environment) {
            watchers[topic] = callback;
            return 1;
        }

        function unwatch(handle) {
        }

        function call(method, input, callback, environment) {
            waiting[method] = callback;
        }

        function answer(method, result, error) {
            const callback = waiting[method];
            delete waiting[method];
            callback(result, error);
        }
    }

    Item {
        id: loader

        property Item item: null

        anchors.fill: parent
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
        name: "PlannerActivity"
        when: windowShown

        function load(component, given) {
            plugin.watchers = {};
            plugin.waiting = {};
            if (loader.item !== null)
                loader.item.destroy();
            loader.item = component.createObject(loader, Object.assign({
                plugin: plugin
            }, given ?? {}));
            verify(loader.item !== null);
        }

        function openPage() {
            load(page);
            tryVerify(() => plugin.watchers["plan"] !== undefined);
            plugin.watchers["plan"](test.plan);
            tryVerify(() => findChild(loader.item, "plannerRow:API") !== null);
        }

        function find(name) {
            return findChild(loader.item, name);
        }

        // The motions of the activity icons shown now.
        function motions() {
            const found = [];
            const walk = item => {
                if (!item.visible)
                    return;
                if (item.motion !== undefined && item.agentState !== undefined)
                    found.push(item.motion);
                for (const child of item.children)
                    walk(child);
            };
            walk(loader.item);
            return found;
        }

        function test_waiting_for_the_plan_breathes_until_it_comes() {
            load(page);
            compare(motions(), ["pulse"]);
            tryVerify(() => plugin.watchers["plan"] !== undefined);
            plugin.watchers["plan"](test.plan);
            tryVerify(() => motions().length === 0);
        }

        function test_looking_at_github_turns_until_it_answers_data() {
            return [
                {
                    tag: "answered",
                    error: null
                },
                {
                    tag: "refused",
                    error: "GitHub is away."
                }
            ];
        }

        function test_looking_at_github_turns_until_it_answers(data) {
            openPage();
            mouseClick(find("plannerSync"));
            compare(find("plannerSync").text, "Looking…");
            compare(motions(), ["spin"]);
            plugin.answer("sync", null, data.error);
            compare(find("plannerSync").text, "Look now");
            compare(motions(), []);
        }

        function test_a_run_turns_while_its_agent_works_and_breathes_while_it_waits_data() {
            return [
                {
                    tag: "queued",
                    motions: ["pulse"]
                },
                {
                    tag: "running",
                    motions: ["spin"]
                },
                {
                    tag: "proposed",
                    motions: []
                },
                {
                    tag: "failed",
                    motions: []
                },
                {
                    tag: "done",
                    motions: []
                }
            ];
        }

        function test_a_run_turns_while_its_agent_works_and_breathes_while_it_waits(data) {
            load(header, {
                thread: {
                    id: "t-1",
                    environmentId: "laptop"
                }
            });
            tryVerify(() => plugin.watchers["threads"] !== undefined);
            plugin.watchers["threads"]({
                "t-1": {
                    runId: "r1",
                    kind: "action",
                    status: data.tag,
                    label: "Plan the week",
                    items: [],
                    changes: 1
                }
            });
            tryVerify(() => find("plannerHeaderTitle").visible);
            compare(motions(), data.motions);
        }

        function test_a_column_sorts_from_the_keyboard_and_a_second_press_undoes_it() {
            openPage();
            const due = find("plannerColumn:due");
            verify(due.activeFocusOnTab);
            verify(!find("plannerColumn:owner").activeFocusOnTab);
            due.forceActiveFocus();
            keyClick(Qt.Key_Return);
            compare(loader.item.working.sortBy, "due");
            keyClick(Qt.Key_Space);
            compare(loader.item.working.sortBy, "manual");
        }
    }
}
