// Run from a hal-c2 checkout with Ljós:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     plugins/cliproxyapi/test/tst_CliProxyApiNarrow.qml
import QtQuick
import QtTest
import HalC2.Shell
import "../ui" as Parts

Item {
    id: test

    // The page has a `plugin` of its own, which hides the id below.
    readonly property QtObject host: plugin

    readonly property var status: ({
            mode: "run",
            state: "running",
            message: "The proxy stopped with code 1 and starts again in 4 seconds.",
            error: "The proxy did not answer its health check in time.",
            pid: 4242,
            restarts: 0,
            output: [],
            version: "8.2.0",
            pinned: "8.1.35",
            latest: "8.2.1",
            binary: "/home/dana/.local/share/hal-c2/plugins/cliproxyapi/bin/cli-proxy-api",
            source: "download",
            address: "http://127.0.0.1:8317",
            takeOverLocalProviders: true,
            oauthProviders: [
                {
                    id: "claude",
                    label: "Claude"
                },
                {
                    id: "antigravity",
                    label: "Antigravity",
                    flow: "redirect"
                },
                {
                    id: "meta",
                    label: "Meta / Muse",
                    flow: "device"
                }
            ],
            instances: [
                {
                    name: "claude",
                    instanceId: "plugin_cliproxyapi_claude",
                    label: "Claude via CLIProxyAPI",
                    state: "added"
                },
                {
                    name: "codex",
                    instanceId: "plugin_cliproxyapi_codex",
                    label: "Codex via CLIProxyAPI",
                    state: "dismissed"
                }
            ]
        })

    readonly property var accounts: [
        {
            id: "claude-user@example.com.json",
            name: "claude-user@example.com.json",
            provider: "claude",
            email: "a.rather.long.name@subsidiary.example.com",
            status: "active",
            message: "",
            disabled: false,
            unavailable: true,
            requiresSignIn: true,
            inferenceVerified: true,
            priority: 10,
            weight: 3,
            success: 120,
            failed: 7,
            nextRetryAfter: 3600,
            recentRequests: 12
        }
    ]

    // A sign-in that waits: through the browser, or with a code to enter there.
    readonly property var redirect: ({
            provider: "claude",
            label: "Claude",
            flow: "redirect",
            url: "https://claude.example.com/oauth/authorize?client_id=0123456789&state=abcdef",
            state: "st-1",
            status: "wait",
            error: null
        })
    readonly property var device: Object.assign({}, redirect, {
        flow: "device",
        userCode: "ABCD-1234",
        expiresIn: 354
    })
    readonly property var failed: Object.assign({}, redirect, {
        status: "error",
        error: "the provider answered 403 (access_denied)"
    })
    property var signIn: redirect

    readonly property var view: ({
            status: status,
            accounts: accounts,
            signIn: signIn,
            usage: [
                {
                    day: "2026-11-19",
                    account: "a.rather.long.name@subsidiary.example.com",
                    model: "claude-opus-5-5",
                    requests: 3,
                    failed: 1,
                    inputTokens: 1000,
                    outputTokens: 500,
                    cachedTokens: 400,
                    reasoningTokens: 0,
                    totalTokens: 1500
                }
            ],
            requests: {
                summary: {
                    requests: 12840,
                    failed: 37,
                    successRate: 99,
                    tokens: 1234567,
                    cachedTokens: 345678,
                    avgLatencyMs: 12300,
                    p95LatencyMs: 45600,
                    inFlight: 2,
                    estimatedCostUsd: 12.34
                },
                items: [
                    {
                        id: "r1",
                        provider: "codex",
                        model: "gpt-5",
                        account: "a.rather.long.name@subsidiary.example.com",
                        failed: true,
                        statusCode: 429,
                        latencyMs: 900,
                        ttftMs: 120,
                        tokens: 1500,
                        reasoningEffort: "high",
                        serviceTier: "priority",
                        errorCode: "rate_limited",
                        error: "rate limited\nretry after 60s, or sign in with another account"
                    }
                ]
            },
            logs: ["2026-11-19 10:00:00 POST /v1/messages?beta=true 200 in 1204 ms"],
            hubs: [
                {
                    id: "h1",
                    label: "The team's hub in the other office",
                    url: "https://hub.example.ts.net:8318",
                    enabled: true
                }
            ],
            keys: [
                {
                    provider: "openai-compatibility",
                    id: "k1",
                    name: "",
                    groupName: "a-group-with-a-long-name",
                    priority: 2,
                    baseUrl: "https://gateway.example.com/openai/v1",
                    keys: ["sk-a…mnop", "sk-b…qrst"],
                    models: [
                        {
                            name: "gpt-5-codex-high",
                            alias: "a-long-alias-for-it"
                        }
                    ]
                },
                {
                    provider: "claude",
                    id: "k2",
                    name: "",
                    baseUrl: "",
                    keys: ["sk-a…mnop"]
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
            if (method === "status")
                callback(test.view, null);
            else
                callback(null, refusal || null);
        }
    }

    Loader {
        id: loader

        width: test.width
        height: test.height
        active: false
        sourceComponent: Parts.CliProxyApiPage {
            plugin: test.host
        }
    }

    TextMetrics {
        id: metrics
    }

    TestCase {
        name: "CliProxyApiNarrow"
        when: windowShown

        function find(name) {
            return findChild(loader.item, name);
        }

        function open() {
            loader.active = false;
            loader.active = true;
            tryVerify(() => loader.status === Loader.Ready && find("cliproxyapiHub:h1") !== null);
            waitForRendering(loader.item);
        }

        function init() {
            open();
        }

        function cleanup() {
            Theme.fontScale = 1;
            loader.width = test.width;
            plugin.environments = ["local"];
            plugin.refusal = "";
            test.signIn = test.redirect;
        }

        function right(item) {
            return Math.round(item.mapToItem(loader.item, item.width, 0).x);
        }

        // What of `root` lies outside it, has its words cut, or is taller than the
        // control it is written on.
        function cut(root) {
            const found = [];
            const walk = (item, control, name) => {
                if (!item.visible)
                    return;
                name = item.objectName || name;
                const at = item.mapToItem(root, 0, 0);
                const typed = item.placeholderText !== undefined;
                if (item.width > 0 && (at.x < -0.5 || at.x + item.width > root.width + 0.5))
                    found.push(name + " from " + Math.round(at.x) + " to " + Math.round(at.x + item.width));
                else if (typed) {
                    // What is typed scrolls; a hint does not.
                    metrics.font = item.font;
                    metrics.text = item.text.length > 0 ? "" : item.placeholderText;
                    const room = item.width - item.leftPadding - item.rightPadding;
                    if (metrics.advanceWidth > room + 1)
                        found.push(name + " has " + Math.round(room) + " px for \"" + metrics.text + "\"");
                    metrics.text = "X";
                    if (metrics.height > item.height)
                        found.push(name + " is lower than its text");
                } else if (item.truncated !== undefined && item.text.length > 0) {
                    if (item.truncated || item.contentWidth > item.width + 1 || item.contentHeight > item.height + 1)
                        found.push(name + " has " + Math.round(item.width) + " x " + Math.round(item.height) + " px for \"" + item.text + "\"");
                    else if (control && item.mapToItem(control, 0, item.height).y > control.height + 1)
                        found.push(name + " is lower than \"" + item.text + "\"");
                }
                if (typed)
                    return;
                const inside = item.clicked !== undefined || item.activated !== undefined ? item : control;
                for (const child of item.children)
                    walk(child, inside, name);
            };
            walk(root, null, "");
            return found;
        }

        function verifyFits(root) {
            waitForRendering(root);
            tryVerify(() => cut(root).length === 0, 1000, cut(root).join("; "));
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

        // hal-c2/hal-c2#3916: at the width of a phone or a side panel, at the normal and
        // at twice the text size, nothing of the page is cut at an edge.
        function test_nothing_is_cut_in_a_narrow_window_data() {
            return widths();
        }

        function test_nothing_is_cut_in_a_narrow_window(data) {
            loader.width = data.width;
            Theme.fontScale = data.scale;
            for (const environments of [["local"], ["local", "a-machine-elsewhere"]]) {
                plugin.environments = environments;
                verifyFits(loader.item);
            }
            verify(find("cliproxyapiRefresh").visible);
            verify(find("cliproxyapiEnvironmentSelect").visible);
            verify(find("cliproxyapiSignInAddress").visible);
            verify(find("cliproxyapiUpdateButton").visible);
            verify(find("cliproxyapiBackToTested").visible);
            // The fields of an OpenAI-compatible group, and a refusal.
            find("cliproxyapiKeyProvider").currentIndex = loader.item.keyProviderList.findIndex(each => each.id === "openai-compatibility");
            plugin.refusal = "The proxy answered 409: another sign-in is still open.";
            find("cliproxyapiRefresh").clicked();
            tryVerify(() => find("cliproxyapiKeyGroup").visible && find("cliproxyapiProblem").visible);
            verifyFits(loader.item);
            for (const signIn of [test.device, test.failed]) {
                test.signIn = signIn;
                open();
                verifyFits(loader.item);
            }
            verify(find("cliproxyapiSignInError").visible);
        }

        // The machine picker comes with a second machine, and must not push Refresh out.
        function test_a_second_machine_leaves_refresh_whole_data() {
            return widths();
        }

        function test_a_second_machine_leaves_refresh_whole(data) {
            loader.width = data.width;
            Theme.fontScale = data.scale;
            plugin.environments = ["local", "a-machine-elsewhere"];
            waitForRendering(loader.item);
            const refresh = find("cliproxyapiRefresh");
            verify(find("cliproxyapiEnvironmentSelect").visible);
            verify(right(refresh) <= data.width - 14, "Refresh ends at " + right(refresh) + " px");
        }

        function test_nothing_of_a_dialog_is_cut_data() {
            return widths();
        }

        function test_nothing_of_a_dialog_is_cut(data) {
            loader.width = data.width;
            loader.height = 780;
            Theme.fontScale = data.scale;
            const remove = find("cliproxyapiRemoveHubDialog");
            remove.label = "The team's hub in the other office";
            for (const dialog of [find("cliproxyapiAddHubDialog"), remove]) {
                // Over the page rather than over this test's whole window.
                dialog.parent = loader.item;
                dialog.open();
                tryVerify(() => dialog.opened);
                verify(dialog.width <= data.width, dialog.objectName + " is " + dialog.width + " px wide");
                verify(dialog.height <= loader.height, dialog.objectName + " is " + dialog.height + " px tall");
                tryVerify(() => cut(dialog.contentItem).length === 0, 1000, cut(dialog.contentItem).join("; "));
                dialog.close();
                tryVerify(() => !dialog.visible);
            }
            loader.height = test.height;
        }

        function sizes(item, found) {
            const words = item.text || item.placeholderText;
            if (item.visible && words && (item.truncated !== undefined || item.placeholderText !== undefined))
                found.push({
                    text: words,
                    size: item.font.pixelSize
                });
            // A chart has no text size to set (hal-c2/ljos-charts#8).
            if (item.objectName !== "cliproxyapiUsageChart")
                for (const child of item.children)
                    sizes(child, found);
            return found;
        }

        // The app's text size reaches every text on the page, and comes back.
        function test_the_text_follows_the_apps_text_size() {
            const before = sizes(loader.item, []);
            verify(before.length > 60, before.length + " texts");
            for (const scale of [2, 1]) {
                Theme.fontScale = scale;
                waitForRendering(loader.item);
                const after = sizes(loader.item, []);
                compare(after.length, before.length);
                const still = after.filter((each, at) => each.size !== before[at].size * scale);
                compare(still.map(each => each.text + " at " + each.size), []);
            }
            compare(find("cliproxyapiBinary").font.pixelSize, Theme.type.caption.size);
        }

        // With room for them, the machine picker and Refresh stay on the line of the
        // proxy's state, at the page's right edge.
        function test_a_wide_page_keeps_its_buttons_beside_the_state() {
            plugin.environments = ["local", "a-machine-elsewhere"];
            waitForRendering(loader.item);
            const refresh = find("cliproxyapiRefresh");
            const picker = find("cliproxyapiEnvironmentSelect");
            compare(right(refresh), loader.item.width - 14);
            compare(picker.mapToItem(refresh, 0, 0).y, 0);
            verify(Math.abs(find("cliproxyapiState").mapToItem(refresh, 0, 0).y) < refresh.height);
        }
    }
}
