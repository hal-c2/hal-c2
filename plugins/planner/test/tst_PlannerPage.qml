// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     plugins/planner/test/tst_PlannerPage.qml
import QtQuick
import QtTest

// A TestCase is never visible, so what it draws lives beside it.
Item {
    id: test

    width: 1200
    height: 800

    function pull(number, url) {
        return {
            repository: "acme/api",
            number: number,
            url: url,
            title: "Routes",
            state: "open"
        };
    }

    readonly property var github: pull(12, "https://github.com/acme/api/pull/12")
    readonly property var gitlab: pull(34, "https://gitlab.example.com/acme/api/-/merge_requests/34")

    QtObject {
        id: plugin

        property var environments: ["local"]
        property var watchers: ({})

        function watch(topic, callback, environment) {
            watchers[environment + "/" + topic] = callback;
            return environment + "/" + topic;
        }

        function unwatch(handle) {
        }

        function call(method, input, callback, environment) {
            callback({}, null);
        }
    }

    Loader {
        id: loader

        width: test.width
        height: test.height
    }

    TestCase {
        name: "PlannerPage"
        when: windowShown

        function find(name) {
            return findChild(loader.item, name);
        }

        function init() {
            plugin.watchers = {};
            loader.source = "";
            loader.setSource(Qt.resolvedUrl("../ui/PlannerPage.qml"), {
                plugin: plugin
            });
            tryVerify(() => loader.status === Loader.Ready && plugin.watchers["local/plan"] !== undefined);
            plugin.watchers["local/plan"]({
                today: "2026-10-20",
                views: [
                    {
                        id: "list",
                        name: "List",
                        layout: "list",
                        fields: ["links"]
                    }
                ],
                items: [
                    {
                        id: "api",
                        title: "API",
                        kind: "task",
                        status: "doing",
                        pullRequests: [test.github, test.gitlab]
                    }
                ]
            });
            waitForRendering(loader.item);
        }

        // hal-c2/hal-c2#3476: GitLab writes a merge request `!34`, GitHub a pull request `#12`.
        function test_a_linked_pull_request_is_named_as_its_host_writes_it() {
            tryVerify(() => find("plannerCell:links") !== null);
            compare(find("plannerCell:links").text, "PR #12 · PR !34");

            loader.item.selectedKey = "local|api";
            tryVerify(() => find("plannerItemPullRequest:34") !== null);
            compare(find("plannerItemPullRequest:12").children[0].text, "PR acme/api#12 Routes · open");
            compare(find("plannerItemPullRequest:34").children[0].text, "PR acme/api!34 Routes · open");
        }
    }
}
