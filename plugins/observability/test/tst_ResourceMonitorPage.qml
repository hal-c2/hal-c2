// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     plugins/observability/test/tst_ResourceMonitorPage.qml
// and with Qt 6, with QT_QPA_PLATFORM=offscreen:
//   "$(qmake6 -query QT_INSTALL_BINS)/qmltestrunner" -import apps/desktop/shell/tests/imports -import packages/qml \
//     -input plugins/observability/test/tst_ResourceMonitorPage.qml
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

    // Five minutes in five second slots, sampled in the first and the last of
    // the three slots before 10:00.
    function historyView() {
        const bucket = (startedAt, average, peak, rss) => ({
                    startedAt: startedAt,
                    avgCpuPercent: average,
                    maxCpuPercent: peak,
                    maxRssBytes: rss,
                    maxProcessCount: 2,
                    ioReadBytes: 0,
                    ioWriteBytes: 2048
                });
        return {
            readAt: "2026-12-02T10:00:00.000Z",
            windowMs: 300000,
            bucketMs: 5000,
            buckets: [bucket("2026-12-02T09:59:50.000Z", 20, 35, 3 * 1024 * 1024 * 1024), bucket("2026-12-02T10:00:00.000Z", 40, 80, 1024 * 1024 * 1024)]
        };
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
        property var history: ({
                buckets: []
            })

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
                callback(history, null);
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
            plugin.history = {
                buckets: []
            };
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

        function test_an_empty_timeline_says_when_it_fills() {
            verify(find("resourceNoHistory").visible);
            verify(find("resourceNoHistory").text.includes("from the first sample"));
            verify(!find("resourceCpu").visible);
        }

        function test_the_timeline_shows_cpu_and_memory_over_the_window() {
            plugin.history = test.historyView();
            mouseClick(find("resourceSampleNow"));
            const cpu = find("resourceCpu");
            tryVerify(() => cpu.visible);
            verify(!find("resourceNoHistory").visible);
            compare(cpu.labels.length, 60);
            compare(cpu.series[0].values.slice(-3), [20, 0, 40]);
            compare(find("resourceMemory").series[0].values.slice(-3), [3, 0, 1]);
            verify(cpu.Accessible.name.includes("28.5% now · highest sample 80.0%"));
        }

        function test_the_timeline_fills_the_page() {
            plugin.history = test.historyView();
            mouseClick(find("resourceSampleNow"));
            tryVerify(() => find("resourceCpu").width > test.width - 40);
        }

        function test_a_slot_without_a_sample_is_not_read_as_zero() {
            plugin.history = test.historyView();
            mouseClick(find("resourceSampleNow"));
            const cpu = find("resourceCpu");
            tryVerify(() => cpu.visible);
            compare(cpu.read(59).rows.map(row => row.value), ["40.0%", "80.0%"]);
            compare(cpu.read(58).rows.map(row => row.name), ["Not sampled"]);
        }

        function test_choosing_a_window_asks_for_it() {
            mouseClick(find("resourceWindow:5m"));
            compare(plugin.calls[plugin.calls.length - 1].input.window, "5m");
            verify(find("resourceWindow:5m").checked);
            verify(!find("resourceWindow:15m").checked);
        }

        function test_a_group_folds_and_unfolds() {
            mouseClick(find("resourceFold:provider"));
            tryVerify(() => find("resourceProcess:20") === null);
            mouseClick(find("resourceFold:provider"));
            tryVerify(() => find("resourceProcess:20") !== null);
        }

        function test_sampling_now_asks_for_a_fresh_sample() {
            const before = plugin.calls.filter(each => each.method === "live").length;
            mouseClick(find("resourceSampleNow"));
            compare(plugin.calls.filter(each => each.method === "live").length, before + 1);
        }

        // What of the page lies outside it, has its words cut, or is written over what
        // is beside it. A process's command may lose its middle.
        function cut() {
            const found = [];
            const walk = (item, control) => {
                if (!item.visible)
                    return;
                const name = item.objectName || control;
                const left = item.mapToItem(loader.item, 0, 0).x;
                if (item.width > 0 && (left < -0.5 || left + item.width > loader.item.width + 0.5))
                    found.push(name + " from " + Math.round(left) + " to " + Math.round(left + item.width));
                else if (item.truncated !== undefined && item.text.length > 0 && !name.startsWith("resourceProcess:") && (item.truncated || item.contentWidth > item.width + 1))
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
        }

        // hal-c2/hal-c2#3906: at the width of a phone or a side panel, at the normal and
        // at twice the text size, nothing of the page is cut at an edge.
        function test_nothing_is_cut_in_a_narrow_window_data() {
            return widths();
        }

        function test_nothing_is_cut_in_a_narrow_window(data) {
            loader.width = data.width;
            Theme.fontScale = data.scale;
            plugin.history = test.historyView();
            for (const environments of [["local"], ["local", "a-machine-elsewhere"]]) {
                plugin.environments = environments;
                mouseClick(find("resourceSampleNow"));
                waitForRendering(loader.item);
                tryVerify(() => cut().length === 0, 1000, cut().join("; "));
                // Its name still says which process it is.
                verify(find("resourceProcess:20").width >= 120, "a process's name has " + find("resourceProcess:20").width + " px");
            }
        }

        // With room beside it, a process's figures stay on the line of its name.
        function test_a_wide_page_keeps_the_controls_and_figures_beside_the_names() {
            const button = find("resourceSampleNow");
            compare(Math.round(button.mapToItem(loader.item, button.width, 0).x), loader.item.width - Theme.space.md);
            verify(button.mapToItem(loader.item, 0, 0).y < Theme.space.md + button.height);
            const process = find("resourceProcess:20");
            verify(process.parent.height < process.height * 1.5);
        }
    }
}
