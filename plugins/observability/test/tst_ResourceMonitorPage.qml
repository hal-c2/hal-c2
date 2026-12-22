// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     plugins/observability/test/tst_ResourceMonitorPage.qml
// and with Qt 6, with QT_QPA_PLATFORM=offscreen:
//   "$(qmake6 -query QT_INSTALL_BINS)/qmltestrunner" -import apps/desktop/shell/tests/imports -import packages/qml \
//     -input plugins/observability/test/tst_ResourceMonitorPage.qml
import QtQuick
import QtTest
import "../ui" as Parts

// A TestCase is never visible, so what it clicks lives beside it.
Item {
    id: test

    // The page has a `plugin` of its own, which hides the id below.
    readonly property QtObject host: plugin

    width: 900
    height: 1200

    function process(pid, command, cpu, rss) {
        return {
            identity: {
                pid: pid
            },
            command: command,
            name: command,
            cpuPercent: cpu,
            residentBytes: rss,
            ioWriteBytesPerSecond: 0
        };
    }

    function liveView(extra) {
        return Object.assign({
            readAt: "2026-12-02T10:00:00.000Z",
            sampleIntervalMs: 2000,
            export: {
                tracesEnabled: false,
                tracesUrl: null,
                metricsEnabled: false,
                metricsUrl: null,
                logsEnabled: false,
                logsUrl: null
            },
            groups: [
                {
                    id: "server",
                    title: "Server",
                    count: 1,
                    cpuPercent: 3.5,
                    residentBytes: 100 * 1024 * 1024,
                    processes: [process(10, "hal-c2-mc", 3.5, 100 * 1024 * 1024)]
                },
                {
                    id: "provider",
                    title: "Providers",
                    count: 1,
                    cpuPercent: 25,
                    residentBytes: 200 * 1024 * 1024,
                    processes: [process(20, "codex app-server", 25, 200 * 1024 * 1024)]
                },
                {
                    id: "terminal",
                    title: "Terminals",
                    count: 0,
                    cpuPercent: 0,
                    residentBytes: 0,
                    processes: []
                }
            ]
        }, extra ?? {});
    }

    // The plugin object a page gets, with the MC part faked: `live` and
    // `history` answer the views above, each call is recorded, `refusal`
    // refuses it.
    QtObject {
        id: plugin

        property var environments: ["local"]
        property var calls: []
        property string refusal: ""
        property var live: test.liveView()

        function watch(topic, callback, environment) {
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
            if (refusal)
                callback(null, refusal);
            else if (method === "live")
                callback(live, null);
            else
                callback({
                    buckets: []
                }, null);
        }
    }

    Loader {
        id: loader

        width: test.width
        height: test.height

        active: false
        sourceComponent: Parts.ResourceMonitorPage {
            plugin: test.host
        }
    }

    TestCase {
        name: "ResourceMonitorPage"
        when: windowShown

        function find(name) {
            return findChild(loader.item, name);
        }

        function init() {
            plugin.calls = [];
            plugin.refusal = "";
            plugin.live = test.liveView();
            plugin.environments = ["local"];
            loader.active = false;
            loader.active = true;
            tryVerify(() => loader.status === Loader.Ready && find("resourceGroup:server") !== null);
            waitForRendering(loader.item);
        }

        function test_processes_are_grouped_by_what_they_are_for() {
            compare(find("resourceGroup:server").text, "1 process · CPU 3.5% · memory 100.00 MB");
            compare(find("resourceGroup:provider").text, "1 process · CPU 25.0% · memory 200.00 MB");
            compare(find("resourceGroup:terminal").text, "0 processes · CPU 0.0% · memory 0 B");
            compare(find("resourceProcess:20").text, "codex app-server");
        }

        function test_no_export_says_traces_stay_local() {
            verify(find("resourceExport").text.includes("only recorded in this MC's local trace file"));
        }

        function test_a_configured_export_names_its_redacted_collector() {
            plugin.live = test.liveView({
                export: {
                    tracesEnabled: true,
                    tracesUrl: "https://collector.example/v1/traces?api_key=%5BREDACTED%5D",
                    metricsEnabled: false,
                    metricsUrl: null,
                    logsEnabled: false,
                    logsUrl: null
                }
            });
            mouseClick(find("resourceSampleNow"));
            tryVerify(() => find("resourceExport").text.includes("collector.example"));
            verify(!find("resourceExport").text.includes("secret"));
        }

        function test_sampling_now_asks_for_a_fresh_sample() {
            const before = plugin.calls.filter(each => each.method === "live").length;
            mouseClick(find("resourceSampleNow"));
            compare(plugin.calls.filter(each => each.method === "live").length, before + 1);
        }
    }
}
