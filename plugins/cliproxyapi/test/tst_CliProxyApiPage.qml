// Run from a hal-c2 checkout with the Ljós CLI:
//   mise run desktop:cli -- test \
//     --import "$PWD/apps/desktop/shell/tests/imports" \
//     --import "$PWD/packages/qml" \
//     "$PWD/plugins/cliproxyapi/test/tst_CliProxyApiPage.qml"
import QtQuick
import QtTest
import HalC2.Shell
import "../ui" as Parts

// A TestCase is never visible, so what it clicks lives beside it.
Item {
    id: test

    width: 900
    height: 900

    function status(extra) {
        return Object.assign({
            mode: "run",
            state: "running",
            message: "",
            pid: 4242,
            restarts: 0,
            output: [],
            version: "8.1.35",
            pinned: "8.1.35",
            latest: null,
            binary: "/data/cliproxyapi/bin/cli-proxy-api",
            source: "download",
            address: "http://127.0.0.1:8317",
            error: null,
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
        }, extra ?? {});
    }

    readonly property var view: ({
            status: test.status(),
            accounts: [
                {
                    id: "claude-user@example.com.json",
                    name: "claude-user@example.com.json",
                    provider: "claude",
                    email: "user@example.com",
                    status: "active",
                    message: "",
                    disabled: false,
                    unavailable: false
                }
            ],
            signIn: null,
            usage: [
                {
                    day: "2026-11-19",
                    account: "user@example.com",
                    model: "claude-opus-5-5",
                    requests: 3,
                    failed: 1,
                    inputTokens: 1000,
                    outputTokens: 500,
                    cachedTokens: 0,
                    reasoningTokens: 0,
                    totalTokens: 1500
                }
            ],
            logs: ["POST /v1/messages 200"],
            hubs: [],
            keys: [
                {
                    provider: "claude",
                    id: "k1",
                    name: "",
                    baseUrl: "",
                    keys: ["sk-a…mnop"]
                }
            ]
        })

    // The plugin object a page gets, with the MC part faked: `status` answers
    // `view`, every other call `answer`, each call is recorded, `refusal` refuses it.
    QtObject {
        id: plugin

        property var environments: ["local"]
        property var watchers: ({})
        property var calls: []
        property string refusal: ""
        property var answer: null
        // Set, a call other than `status` waits here for the test to answer it.
        property bool hold: false
        property var held: null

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
            if (hold && method !== "status")
                held = callback;
            else if (refusal)
                callback(null, refusal);
            else
                callback(method === "status" ? test.view : answer, null);
        }

        function publish(topic, value) {
            watchers["local/" + topic](value);
        }
    }

    Item {
        id: loader

        property Item item: null

        width: test.width
        height: test.height
    }

    Component {
        id: pageComponent

        Parts.CliProxyApiPage {
            width: loader.width
            height: loader.height
        }
    }

    TestCase {
        name: "CliProxyApiPage"
        when: windowShown

        function find(name) {
            return findChild(loader.item, name);
        }

        function collectTexts(item) {
            if (!item)
                return [];
            let out = [];
            if (typeof item.text === "string" && item.text.length > 0)
                out.push(item.text);
            const kids = item.children || [];
            for (let i = 0; i < kids.length; i++)
                out = out.concat(collectTexts(kids[i]));
            return out;
        }

        function asked() {
            return plugin.calls.filter(each => each.method !== "status");
        }

        function init() {
            plugin.watchers = {};
            plugin.calls = [];
            plugin.refusal = "";
            plugin.answer = null;
            plugin.hold = false;
            plugin.held = null;
            plugin.environments = ["local"];
            if (loader.item !== null) {
                loader.item.destroy();
                loader.item = null;
            }
            loader.item = pageComponent.createObject(loader, {
                plugin: plugin
            });
            tryVerify(() => loader.item !== null && plugin.watchers["local/logs"] !== undefined);
            waitForRendering(loader.item);
        }

        function test_the_page_shows_what_status_answers() {
            compare(find("cliproxyapiState").text, "Running CLIProxyAPI 8.1.35 at http://127.0.0.1:8317");
            verify(find("cliproxyapiAccount:claude-user@example.com.json") !== null);
            verify(find("cliproxyapiUsage:user@example.com").text.indexOf("claude-opus-5-5") >= 0);
            verify(find("cliproxyapiUsage:user@example.com").text.indexOf("1 failed") >= 0);
            verify(find("cliproxyapiKey:claude:0") !== null);
            compare(find("cliproxyapiLog").text, "POST /v1/messages 200");
            verify(!find("cliproxyapiRetry").visible);
        }

        function test_topics_replace_what_the_page_shows() {
            plugin.publish("logs", {
                lines: ["GET /v1/models 200", "POST /v1/messages 429"]
            });
            plugin.publish("accounts", {
                accounts: [],
                signIn: null
            });
            compare(find("cliproxyapiLog").text, "GET /v1/models 200\nPOST /v1/messages 429");
            // A Repeater deletes a row it dropped later.
            tryVerify(() => find("cliproxyapiAccount:claude-user@example.com.json") === null);
        }

        function test_a_proxy_without_usage_says_why() {
            verify(!find("cliproxyapiUsageNote").visible);
            plugin.publish("usage", {
                rows: [],
                days: 7,
                note: "usage statistics are disabled"
            });
            compare(find("cliproxyapiUsageNote").text, "The proxy gives no usage: usage statistics are disabled");
            verify(find("cliproxyapiUsageNote").visible);
            verify(!find("cliproxyapiNoUsage").visible);
            plugin.publish("usage", {
                rows: [],
                days: 7,
                note: null
            });
            verify(!find("cliproxyapiUsageNote").visible);
            verify(find("cliproxyapiNoUsage").visible);
        }

        function test_a_deleted_instance_is_added_back() {
            verify(!find("cliproxyapiAddBack:claude").visible);
            verify(find("cliproxyapiAddBack:codex").visible);
            mouseClick(find("cliproxyapiAddBack:codex"));
            compare(asked(), [
                {
                    method: "addInstance",
                    input: {
                        name: "codex"
                    }
                }
            ]);
        }

        function test_an_instance_the_host_refused_says_why_and_offers_nothing() {
            const reason = "plugin_cliproxyapi_codex is a provider instance of the user's: a plugin reaches only the ones it added.";
            plugin.publish("status", test.status({
                instances: [
                    {
                        name: "codex",
                        instanceId: "plugin_cliproxyapi_codex",
                        label: "Codex via CLIProxyAPI",
                        state: "taken",
                        message: reason
                    }
                ]
            }));
            tryVerify(() => find("cliproxyapiInstanceText:codex") !== null);
            compare(find("cliproxyapiInstanceText:codex").text, "Codex via CLIProxyAPI · not added: " + reason);
            verify(!find("cliproxyapiAddBack:codex").visible);
        }

        function test_an_instance_the_mc_could_not_list_is_not_said_to_be_added() {
            const reason = "cliproxyapi was not granted the permission to configure provider instances (providers:configure).";
            plugin.publish("status", test.status({
                instances: [
                    {
                        name: "claude",
                        instanceId: "plugin_cliproxyapi_claude",
                        label: "Claude via CLIProxyAPI",
                        state: "unknown",
                        message: reason
                    }
                ]
            }));
            tryVerify(() => find("cliproxyapiInstanceText:claude") !== null);
            compare(find("cliproxyapiInstanceText:claude").text, "Claude via CLIProxyAPI · cannot be checked: " + reason);
        }

        function test_an_instance_withheld_from_refused_settings_says_why() {
            const reason = "Connect over http only to a proxy on this machine (127.0.0.1, localhost); use https for one elsewhere.";
            plugin.publish("status", test.status({
                instances: [
                    {
                        name: "claude",
                        instanceId: "plugin_cliproxyapi_claude",
                        label: "Claude via CLIProxyAPI",
                        state: "withheld",
                        message: reason
                    }
                ]
            }));
            tryVerify(() => find("cliproxyapiInstanceText:claude") !== null);
            compare(find("cliproxyapiInstanceText:claude").text, "Claude via CLIProxyAPI · not added: " + reason);
        }

        function test_an_instance_the_mc_could_not_remove_says_so_and_offers_nothing() {
            const reason = "Could not read settings.json. Fix or remove it, then save again.";
            plugin.publish("status", test.status({
                instances: [
                    {
                        name: "claude",
                        instanceId: "plugin_cliproxyapi_claude",
                        label: "Claude via CLIProxyAPI",
                        state: "remove_failed",
                        message: reason
                    }
                ]
            }));
            tryVerify(() => find("cliproxyapiInstanceText:claude") !== null);
            compare(find("cliproxyapiInstanceText:claude").text, "Claude via CLIProxyAPI · could not be removed: " + reason);
            verify(!find("cliproxyapiAddBack:claude").visible);
        }

        function test_signing_in_shows_the_address_and_takes_the_one_pasted_back() {
            mouseClick(find("cliproxyapiSignIn:claude"));
            plugin.publish("accounts", {
                accounts: test.view.accounts,
                signIn: {
                    provider: "claude",
                    state: "st-1",
                    url: "https://claude.ai/oauth/authorize?state=st-1",
                    status: "wait",
                    error: null
                }
            });
            compare(find("cliproxyapiSignInUrl").text, "https://claude.ai/oauth/authorize?state=st-1");
            verify(find("cliproxyapiSignInHelp").text.indexOf("paste it below") >= 0);
            verify(!find("cliproxyapiSignIn:codex").enabled);
            find("cliproxyapiSignInAddress").text = "http://localhost:54545/callback?code=abc&state=st-1";
            mouseClick(find("cliproxyapiFinishSignIn"));
            compare(asked(), [
                {
                    method: "signIn",
                    input: {
                        provider: "claude"
                    }
                },
                {
                    method: "finishSignIn",
                    input: {
                        address: "http://localhost:54545/callback?code=abc&state=st-1"
                    }
                }
            ]);
            compare(find("cliproxyapiSignInAddress").text, "");
        }

        function test_signing_in_with_cluster_callback_listener_keeps_paste_as_backup() {
            plugin.publish("accounts", {
                accounts: test.view.accounts,
                signIn: {
                    provider: "claude",
                    state: "st-auto",
                    url: "https://claude.ai/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A54545%2Fcallback&state=st-auto",
                    status: "wait",
                    callbackListening: true,
                    error: null
                }
            });
            verify(find("cliproxyapiSignInHelp").text.indexOf("finishes automatically") >= 0);
            verify(find("cliproxyapiSignInHelp").text.indexOf("backup") >= 0);
            verify(find("cliproxyapiSignInAddress").parent.visible);
            find("cliproxyapiSignInAddress").text = "http://localhost:54545/callback?code=manual&state=st-auto";
            mouseClick(find("cliproxyapiFinishSignIn"));
            compare(asked(), [
                {
                    method: "finishSignIn",
                    input: {
                        address: "http://localhost:54545/callback?code=manual&state=st-auto"
                    }
                }
            ]);
        }

        function test_a_failed_sign_in_says_why_and_is_dismissed() {
            plugin.publish("accounts", {
                accounts: [],
                signIn: {
                    provider: "codex",
                    state: "st-2",
                    url: "",
                    status: "error",
                    error: "state mismatch"
                }
            });
            compare(find("cliproxyapiSignInError").text, "The sign-in failed: state mismatch");
            compare(find("cliproxyapiCancelSignIn").text, "Dismiss");
            mouseClick(find("cliproxyapiCancelSignIn"));
            compare(asked(), [
                {
                    method: "cancelSignIn",
                    input: {}
                }
            ]);
        }

        function test_an_account_is_switched_off_and_removed() {
            mouseClick(find("cliproxyapiToggle:claude-user@example.com.json"));
            mouseClick(find("cliproxyapiRemove:claude-user@example.com.json"));
            compare(asked(), [
                {
                    method: "toggleAccount",
                    input: {
                        name: "claude-user@example.com.json",
                        disabled: true
                    }
                },
                {
                    method: "removeAccount",
                    input: {
                        name: "claude-user@example.com.json"
                    }
                }
            ]);
        }

        function test_a_key_is_added_and_removed() {
            verify(!find("cliproxyapiAddKey").enabled);
            find("cliproxyapiKeyValue").text = "sk-ant-new";
            mouseClick(find("cliproxyapiAddKey"));
            mouseClick(find("cliproxyapiRemoveKey:claude:k1"));
            compare(asked(), [
                {
                    method: "addKey",
                    input: {
                        provider: "claude",
                        apiKey: "sk-ant-new",
                        baseUrl: ""
                    }
                },
                {
                    method: "removeKey",
                    input: {
                        provider: "claude",
                        id: "k1"
                    }
                }
            ]);
            compare(find("cliproxyapiKeyValue").text, "");
        }

        function test_a_refused_key_is_retried() {
            plugin.publish("status", test.status({
                state: "blocked",
                message: "invalid management key"
            }));
            compare(find("cliproxyapiState").text, "CLIProxyAPI refused the management key");
            compare(find("cliproxyapiMessage").text, "invalid management key");
            verify(find("cliproxyapiRetry").visible);
            verify(!find("cliproxyapiSignIn:claude").enabled);
            plugin.answer = test.view;
            mouseClick(find("cliproxyapiRetry"));
            compare(asked(), [
                {
                    method: "retry",
                    input: {}
                }
            ]);
            compare(find("cliproxyapiState").text, "Running CLIProxyAPI 8.1.35 at http://127.0.0.1:8317");
        }

        function test_the_tested_release_says_so_and_offers_no_way_back() {
            compare(find("cliproxyapiState").text, "Running CLIProxyAPI 8.1.35 at http://127.0.0.1:8317");
            compare(find("cliproxyapiBinary").text, "/data/cliproxyapi/bin/cli-proxy-api (downloaded, the release this plugin was tested with)");
            verify(!find("cliproxyapiUpdate").visible);
            verify(!find("cliproxyapiUntested").visible);
        }

        function test_a_newer_release_is_offered_and_updated_to_from_the_page() {
            plugin.publish("status", test.status({
                latest: "8.2.0"
            }));
            compare(find("cliproxyapiUpdate").text, "CLIProxyAPI 8.2.0 is out. This plugin was tested with 8.1.35.");
            verify(find("cliproxyapiUpdate").text.indexOf("set its binary") < 0);
            verify(find("cliproxyapiUpdateButton").visible);
            compare(find("cliproxyapiUpdateButton").text, "Update to 8.2.0");
            plugin.answer = {
                status: test.status({
                    latest: "8.2.0",
                    update: { version: "8.2.0", state: "downloading", message: null }
                })
            };
            mouseClick(find("cliproxyapiUpdateButton"));
            compare(asked(), [
                {
                    method: "useRelease",
                    input: { version: "8.2.0" }
                }
            ]);
            compare(find("cliproxyapiUpdateProgress").text, "Downloading CLIProxyAPI 8.2.0… The proxy keeps running 8.1.35 until the download is checked.");
            verify(!find("cliproxyapiUpdateButton").enabled);
        }

        function test_a_failed_update_says_what_failed_and_that_the_proxy_still_runs() {
            plugin.publish("status", test.status({
                latest: "8.2.0",
                update: { version: "8.2.0", state: "failed", message: "CLIProxyAPI_8.2.0_linux_amd64.tar.gz does not match the release's checksum." }
            }));
            compare(find("cliproxyapiUpdateProgress").text, "CLIProxyAPI 8.2.0 was not installed: CLIProxyAPI_8.2.0_linux_amd64.tar.gz does not match the release's checksum. The proxy still runs 8.1.35.");
            compare(find("cliproxyapiUpdateProgress").color, "error");
            verify(find("cliproxyapiUpdateButton").enabled);
        }

        function test_a_newer_release_running_offers_the_way_back_to_the_tested_one() {
            plugin.publish("status", test.status({
                version: "8.2.0",
                binary: "/data/cliproxyapi/bin/8.2.0/cli-proxy-api"
            }));
            compare(find("cliproxyapiState").text, "Running CLIProxyAPI 8.2.0 at http://127.0.0.1:8317");
            compare(find("cliproxyapiUntested").text, "Running CLIProxyAPI 8.2.0, newer than 8.1.35, the release this plugin was tested with.");
            compare(find("cliproxyapiBinary").text, "/data/cliproxyapi/bin/8.2.0/cli-proxy-api (downloaded, newer than the tested release)");
            compare(find("cliproxyapiBackToTested").text, "Back to 8.1.35 (tested)");
            plugin.answer = { status: test.status() };
            mouseClick(find("cliproxyapiBackToTested"));
            compare(asked(), [
                {
                    method: "useRelease",
                    input: { version: "8.1.35" }
                }
            ]);
            verify(!find("cliproxyapiUntested").visible);
        }

        function test_a_binary_of_the_users_is_theirs_to_update() {
            plugin.publish("status", test.status({
                version: null,
                binary: "/usr/bin/cli-proxy-api",
                source: "path",
                latest: "8.2.0"
            }));
            compare(find("cliproxyapiState").text, "Running CLIProxyAPI at http://127.0.0.1:8317");
            compare(find("cliproxyapiUpdate").text, "CLIProxyAPI 8.2.0 is out. The proxy runs the cli-proxy-api found on PATH, which the plugin does not update.");
            verify(!find("cliproxyapiUpdateButton").visible);
            verify(!find("cliproxyapiUntested").visible);
            plugin.publish("status", test.status({
                version: null,
                binary: "/opt/cli-proxy-api",
                source: "setting",
                latest: "8.2.0"
            }));
            compare(find("cliproxyapiUpdate").text, "CLIProxyAPI 8.2.0 is out. The proxy runs the cli-proxy-api set in the plugin's settings, which the plugin does not update.");
            verify(!find("cliproxyapiUpdateButton").visible);
        }

        function test_inputs_typed_for_one_environment_do_not_reach_another() {
            plugin.hold = true;
            find("cliproxyapiKeyValue").text = "sk-ant-local";
            find("cliproxyapiKeyBase").text = "https://a.example";
            mouseClick(find("cliproxyapiAddKey"));
            plugin.environments = ["local", "work"];
            loader.item.environment = "work";
            compare(find("cliproxyapiKeyValue").text, "");
            compare(find("cliproxyapiKeyBase").text, "");
            // The first environment's late success must not clear what this one holds.
            find("cliproxyapiKeyValue").text = "sk-ant-work";
            plugin.held({}, null);
            compare(find("cliproxyapiKeyValue").text, "sk-ant-work");
        }

        function test_an_open_hub_dialog_does_not_carry_its_key_to_another_environment() {
            // The remove dialog first, on this environment: closed the same
            // way, its hub forgotten.
            plugin.publish("hubs", {
                hubs: [
                    {
                        id: "cliproxy-hub.example",
                        label: "Team hub",
                        url: "https://hub.example",
                        enabled: true
                    }
                ]
            });
            tryVerify(() => find("cliproxyapiHubRemove:cliproxy-hub.example") !== null);
            mouseClick(find("cliproxyapiHubRemove:cliproxy-hub.example"));
            tryVerify(() => find("cliproxyapiRemoveHubDialog")?.visible === true);
            plugin.environments = ["local", "work"];
            loader.item.environment = "work";
            verify(find("cliproxyapiRemoveHubDialog")?.visible !== true);
            compare(asked(), []);
            // Then the add dialog, typed on "work" and abandoned by a switch.
            mouseClick(find("cliproxyapiAddHub"));
            tryVerify(() => find("cliproxyapiAddHubDialog")?.visible === true);
            find("cliproxyapiHubUrl").text = "https://hub.example";
            find("cliproxyapiHubKey").text = "machine-b-secret";
            find("cliproxyapiHubLabel").text = "Team hub";
            loader.item.environment = "local";
            verify(find("cliproxyapiAddHubDialog")?.visible !== true);
            compare(find("cliproxyapiHubUrl").text, "");
            compare(find("cliproxyapiHubKey").text, "");
            compare(find("cliproxyapiHubLabel").text, "");
            compare(asked(), []);
        }

        function test_a_reply_from_an_environment_the_page_left_is_dropped() {
            plugin.hold = true;
            mouseClick(find("cliproxyapiRemove:claude-user@example.com.json"));
            plugin.environments = ["local", "work"];
            loader.item.environment = "work";
            plugin.held(null, "the proxy said: auth file not found");
            compare(find("cliproxyapiProblem").text, "");
        }

        function test_hubs_are_listed_and_switched_off() {
            // Less above them, so the rows are on the page a click can reach.
            plugin.publish("accounts", {
                accounts: [],
                signIn: null
            });
            plugin.publish("usage", {
                rows: [],
                days: 7,
                note: null
            });
            plugin.publish("keys", {
                keys: []
            });
            verify(find("cliproxyapiNoHubs").visible);
            plugin.publish("hubs", {
                hubs: [
                    {
                        id: "cliproxy-hub.example.ts.net-8318",
                        label: "Team hub",
                        url: "https://hub.example.ts.net:8318",
                        enabled: true
                    },
                    {
                        id: "cliproxy-hub.old",
                        label: "hub.old",
                        url: "https://hub.old",
                        enabled: false
                    }
                ]
            });
            tryVerify(() => find("cliproxyapiHubLabel:cliproxy-hub.example.ts.net-8318") !== null);
            compare(find("cliproxyapiHubLabel:cliproxy-hub.example.ts.net-8318").text, "Team hub");
            verify(!find("cliproxyapiNoHubs").visible);
            // The rows settle one below the other before a click can tell them apart.
            tryVerify(() => find("cliproxyapiHubToggle:cliproxy-hub.example.ts.net-8318").mapToItem(null, 0, 0).y < find("cliproxyapiHubToggle:cliproxy-hub.old").mapToItem(null, 0, 0).y);
            mouseClick(find("cliproxyapiHubToggle:cliproxy-hub.example.ts.net-8318"));
            compare(JSON.stringify(asked()), JSON.stringify([
                {
                    method: "toggleHub",
                    input: {
                        id: "cliproxy-hub.example.ts.net-8318",
                        enabled: false
                    }
                }
            ]));
        }

        function test_adding_a_hub_needs_its_url_and_key_and_trims_them() {
            mouseClick(find("cliproxyapiAddHub"));
            tryVerify(() => find("cliproxyapiAddHubDialog")?.visible === true);
            verify(!find("cliproxyapiAddHubConfirm").enabled);
            find("cliproxyapiHubUrl").text = " https://hub.example ";
            verify(!find("cliproxyapiAddHubConfirm").enabled);
            find("cliproxyapiHubKey").text = " secret ";
            find("cliproxyapiHubLabel").text = " Team hub ";
            verify(find("cliproxyapiAddHubConfirm").enabled);
            mouseClick(find("cliproxyapiAddHubConfirm"));
            compare(asked(), [
                {
                    method: "addHub",
                    input: {
                        url: "https://hub.example",
                        key: "secret",
                        label: "Team hub"
                    }
                }
            ]);
        }

        function test_cancelling_the_add_hub_dialog_adds_nothing() {
            mouseClick(find("cliproxyapiAddHub"));
            tryVerify(() => find("cliproxyapiAddHubDialog")?.visible === true);
            find("cliproxyapiHubUrl").text = "https://hub.example";
            find("cliproxyapiHubKey").text = "secret";
            mouseClick(find("cliproxyapiAddHubCancel"));
            compare(asked(), []);
            // Opening it again shows empty fields.
            mouseClick(find("cliproxyapiAddHub"));
            tryVerify(() => find("cliproxyapiAddHubDialog")?.visible === true);
            compare(find("cliproxyapiHubUrl").text, "");
            compare(find("cliproxyapiHubKey").text, "");
        }

        function test_removing_a_hub_asks_first() {
            plugin.publish("hubs", {
                hubs: [
                    {
                        id: "cliproxy-hub.example",
                        label: "Team hub",
                        url: "https://hub.example",
                        enabled: true
                    }
                ]
            });
            tryVerify(() => find("cliproxyapiHubRemove:cliproxy-hub.example") !== null);
            mouseClick(find("cliproxyapiHubRemove:cliproxy-hub.example"));
            compare(asked(), []);
            tryVerify(() => find("cliproxyapiRemoveHubDialog")?.visible === true);
            compare(find("cliproxyapiRemoveHubDialog").heading, "Remove Team hub?");
            mouseClick(find("cliproxyapiRemoveHubConfirm"));
            compare(asked(), [
                {
                    method: "removeHub",
                    input: {
                        id: "cliproxy-hub.example"
                    }
                }
            ]);
        }

        function test_a_refusal_shows() {
            plugin.refusal = "the proxy said: auth file not found";
            mouseClick(find("cliproxyapiRemove:claude-user@example.com.json"));
            compare(find("cliproxyapiProblem").text, plugin.refusal);
        }

        function test_kpi_tiles_summarise_the_proxy() {
            compare(find("cliproxyapiKpiAccounts").value, "1/1");
            compare(find("cliproxyapiKpiRequests").title, "Requests (7d)");
            compare(find("cliproxyapiKpiTokens").title, "Tokens (7d)");
            verify(find("cliproxyapiKpiRequests").value.indexOf("3") >= 0);
            verify(find("cliproxyapiKpiRequests").value.indexOf("67%") >= 0);
            compare(find("cliproxyapiKpiTokens").value, "1.5k");
            verify(find("cliproxyapiKpiTokens").sub.indexOf("no cost tracked") >= 0);
            verify(find("cliproxyapiKpiLatency").sub.indexOf("0 in flight") >= 0);
        }

        function test_kpi_tiles_use_the_requests_summary_when_given() {
            plugin.publish("requests", {
                summary: {
                    requests: 40,
                    failed: 2,
                    successRate: 95,
                    tokens: 1234567,
                    inputTokens: 1000000,
                    outputTokens: 200000,
                    reasoningTokens: 30000,
                    cachedTokens: 4567,
                    avgLatencyMs: 420,
                    p95LatencyMs: 1200,
                    avgTtftMs: 120,
                    estimatedCostUsd: 1.23,
                    inFlight: 2
                },
                items: []
            });
            tryVerify(() => find("cliproxyapiKpiTokens").value === "1.2M");
            compare(find("cliproxyapiKpiRequests").title, "Recent requests");
            compare(find("cliproxyapiKpiTokens").title, "Recent tokens");
            verify(find("cliproxyapiKpiRequests").value.indexOf("95%") >= 0);
            verify(find("cliproxyapiKpiTokens").sub.indexOf("cached") >= 0);
            verify(find("cliproxyapiKpiTokens").sub.indexOf("$1.23") >= 0);
            verify(find("cliproxyapiKpiLatency").value.indexOf("420") >= 0);
            verify(find("cliproxyapiKpiLatency").sub.indexOf("2 in flight") >= 0);
        }

        function test_the_takeover_switch_calls_set_take_over() {
            verify(find("cliproxyapiTakeOverSwitch") !== null);
            compare(find("cliproxyapiTakeOverSwitch").checked, false);
            compare(find("cliproxyapiInstanceBadge:claude").text, "Added");
            mouseClick(find("cliproxyapiTakeOverSwitch"));
            compare(asked(), [
                {
                    method: "setTakeOver",
                    input: {
                        enabled: true
                    }
                }
            ]);
        }

        function test_taken_over_instances_say_routed() {
            plugin.publish("status", test.status({
                takeOverLocalProviders: true,
                instances: [
                    {
                        name: "claude",
                        instanceId: "claudeAgent",
                        label: "Claude Code",
                        state: "routed"
                    },
                    {
                        name: "codex",
                        instanceId: "plugin_cliproxyapi_codex",
                        label: "Codex via CLIProxyAPI",
                        state: "added"
                    }
                ]
            }));
            tryVerify(() => find("cliproxyapiInstanceBadge:claude").text === "Routed");
            compare(find("cliproxyapiInstanceBadge:claude").color, "primary");
            // A standalone "added" instance stays "Added" even while takeover is enabled.
            compare(find("cliproxyapiInstanceBadge:codex").text, "Added");
            compare(find("cliproxyapiInstanceBadge:codex").color, "success");
        }

        function test_takeover_switch_reverts_when_set_take_over_fails() {
            plugin.refusal = "cannot update settings";
            compare(find("cliproxyapiTakeOverSwitch").checked, false);
            mouseClick(find("cliproxyapiTakeOverSwitch"));
            tryVerify(() => find("cliproxyapiProblem").text === "cannot update settings");
            compare(find("cliproxyapiTakeOverSwitch").checked, false);
        }

        function test_routing_select_syncs_with_status_and_reverts_on_error() {
            compare(find("cliproxyapiRoutingStrategy").currentIndex, 0);
            plugin.refusal = "proxy refused strategy";
            find("cliproxyapiRoutingStrategy").currentIndex = 2;
            find("cliproxyapiRoutingStrategy").activated(2);
            tryVerify(() => find("cliproxyapiProblem").text === "proxy refused strategy");
            compare(find("cliproxyapiRoutingStrategy").currentIndex, 0);
            plugin.refusal = "";
            plugin.publish("status", test.status({
                routingStrategy: "weighted-round-robin"
            }));
            tryVerify(() => find("cliproxyapiRoutingStrategy").currentIndex === 1);
        }

        function test_zero_live_requests_falls_back_to_usage_and_empty_shows_zero() {
            plugin.publish("requests", {
                summary: {
                    requests: 0,
                    failed: 0,
                    successRate: null,
                    tokens: 0,
                    cachedTokens: 0
                },
                items: []
            });
            // Falls back to 7d usage (3 requests, 1 failed => 67%)
            tryVerify(() => find("cliproxyapiKpiRequests").value === "3 · 67%");
            plugin.publish("usage", {
                rows: [],
                note: ""
            });
            tryVerify(() => find("cliproxyapiKpiRequests").value === "0");
            compare(find("cliproxyapiKpiRequests").description, "no requests yet");
        }

        function test_the_routing_strategy_calls_set_routing() {
            compare(find("cliproxyapiRoutingStrategy").currentIndex, 0);
            plugin.publish("status", test.status({
                routingStrategy: "fill-first"
            }));
            tryVerify(() => find("cliproxyapiRoutingStrategy").currentIndex === 2);
            find("cliproxyapiRoutingStrategy").activated(2);
            compare(asked(), [
                {
                    method: "setRouting",
                    input: {
                        strategy: "fill-first"
                    }
                }
            ]);
        }

        function test_signing_in_to_another_provider_uses_its_button() {
            plugin.publish("status", test.status({
                oauthProviders: [
                    {
                        id: "claude",
                        label: "Claude"
                    },
                    {
                        id: "kimi",
                        label: "Kimi"
                    }
                ]
            }));
            tryVerify(() => find("cliproxyapiSignIn:kimi") !== null);
            compare(find("cliproxyapiSignIn:kimi").text, "Sign in to Kimi");
            mouseClick(find("cliproxyapiSignIn:kimi"));
            compare(asked(), [
                {
                    method: "signIn",
                    input: {
                        provider: "kimi"
                    }
                }
            ]);
        }

        function test_a_device_code_sign_in_shows_the_code_to_copy() {
            plugin.publish("accounts", {
                accounts: [],
                signIn: {
                    provider: "kimi",
                    label: "Kimi",
                    flow: "device",
                    url: "https://www.kimi.com/oauth/device",
                    state: "st-9",
                    userCode: "ABCD-1234",
                    expiresIn: 354,
                    status: "wait",
                    error: null
                }
            });
            tryVerify(() => find("cliproxyapiDeviceCode") !== null);
            compare(find("cliproxyapiDeviceCode").text, "ABCD-1234");
            verify(find("cliproxyapiSignInHelp").text.indexOf("enter the code") >= 0);
            compare(find("cliproxyapiDeviceHint").text, "Code valid for 5:54");
            verify(!find("cliproxyapiSignInAddress").parent.visible);
            compare(find("cliproxyapiCancelSignIn").text, "Cancel");
            mouseClick(find("cliproxyapiCopyDeviceCode"));
            compare(Shell.clipboard, "ABCD-1234");
            mouseClick(find("cliproxyapiCancelSignIn"));
            compare(asked(), [
                {
                    method: "cancelSignIn",
                    input: {}
                }
            ]);
        }

        function test_an_account_is_verified_and_its_cooldown_reset() {
            plugin.publish("accounts", {
                accounts: [
                    {
                        id: "claude-a@example.com.json",
                        name: "claude-a@example.com.json",
                        provider: "claude",
                        email: "a@example.com",
                        label: "Work Claude",
                        status: "active",
                        statusMessage: "rate limited",
                        message: "",
                        disabled: false,
                        unavailable: true,
                        authIndex: 2,
                        priority: 5,
                        weight: 2,
                        note: "team account",
                        success: 12,
                        failed: 3,
                        nextRetryAfter: 120
                    }
                ],
                signIn: null
            });
            tryVerify(() => find("cliproxyapiVerify:claude-a@example.com.json") !== null);
            const accountCard = find("cliproxyapiAccount:claude-a@example.com.json");
            verify(accountCard !== null);
            verify(collectTexts(accountCard).some(t => t.indexOf("rate limited") >= 0 && t.indexOf("team account") >= 0));
            verify(find("cliproxyapiResetCooldown:claude-a@example.com.json").visible);
            mouseClick(find("cliproxyapiVerify:claude-a@example.com.json"));
            mouseClick(find("cliproxyapiResetCooldown:claude-a@example.com.json"));
            compare(asked(), [
                {
                    method: "verifyAccount",
                    input: {
                        name: "claude-a@example.com.json",
                        authIndex: 2
                    }
                },
                {
                    method: "resetCooldown",
                    input: {
                        authIndex: 2
                    }
                }
            ]);
        }

        function test_device_providers_say_they_sign_in_with_a_code() {
            plugin.publish("status", test.status({
                oauthProviders: [
                    { id: "antigravity", label: "Antigravity", flow: "redirect" },
                    { id: "meta", label: "Meta / Muse", flow: "device" },
                    { id: "zai", label: "Z.ai", flow: "device" }
                ]
            }));
            tryVerify(() => find("cliproxyapiSignIn:zai") !== null);
            compare(find("cliproxyapiSignIn:antigravity").text, "Sign in to Antigravity");
            compare(find("cliproxyapiSignIn:meta").text, "Sign in to Meta / Muse with a code");
            compare(find("cliproxyapiSignIn:zai").text, "Sign in to Z.ai with a code");
            plugin.publish("accounts", {
                accounts: [{ id: "zai-u@example.com.json", name: "zai-u@example.com.json", provider: "zai", email: "u@example.com", status: "active", disabled: false, unavailable: false }],
                signIn: null
            });
            // An account of a provider the proxy's plugin added takes the proxy's name for it.
            tryVerify(() => find("cliproxyapiAccount:zai-u@example.com.json") !== null);
            verify(collectTexts(find("cliproxyapiAccount:zai-u@example.com.json")).some(t => t === "Z.ai · u@example.com"));
        }

        function test_signing_in_again_targets_the_one_credential() {
            const one = { id: "one.json", name: "one.json", provider: "claude", email: "one@example.com", status: "error", disabled: false, unavailable: false, authIndex: 2, requiresSignIn: true };
            plugin.publish("accounts", { accounts: [one], signIn: null });
            tryVerify(() => find("cliproxyapiSignInAgain:one.json") !== null);
            verify(find("cliproxyapiNeedsSignIn:one.json").visible);
            mouseClick(find("cliproxyapiSignInAgain:one.json"));
            compare(asked(), [
                {
                    method: "signIn",
                    input: { provider: "claude", name: "one.json", authIndex: 2 }
                }
            ]);
            // Only one sign-in waits at a time.
            plugin.publish("accounts", {
                accounts: [one],
                signIn: { provider: "claude", flow: "redirect", url: "https://claude.ai/oauth/authorize?state=st-2", state: "st-2", status: "wait", error: null }
            });
            tryVerify(() => !find("cliproxyapiSignInAgain:one.json").enabled);
        }

        function test_rich_account_health_is_shown() {
            plugin.publish("accounts", {
                accounts: [
                    {
                        id: "claude-user@example.com.json",
                        name: "claude-user@example.com.json",
                        provider: "claude",
                        email: "user@example.com",
                        label: "Work account",
                        account: "team",
                        status: "active",
                        statusMessage: "Inference verified",
                        disabled: false,
                        unavailable: false,
                        authIndex: 4,
                        priority: 3,
                        weight: 2,
                        note: "Secondary pool",
                        success: 9,
                        failed: 3,
                        recentRequests: 12,
                        nextRetryAfter: 0,
                        requiresSignIn: false,
                        inferenceVerified: true,
                        quota: { label: "Team quota", used: 12 }
                    }
                ],
                signIn: null
            });
            const name = "claude-user@example.com.json";
            tryVerify(() => find("cliproxyapiAccountLine:" + name) !== null);
            compare(find("cliproxyapiAccountLine:" + name).text, "Work account · team · active · Inference verified · Secondary pool");
            verify(find("cliproxyapiVerified:" + name).visible);
            verify(!find("cliproxyapiNeedsSignIn:" + name).visible);
            verify(!find("cliproxyapiResetCooldown:" + name).visible);
            compare(find("cliproxyapiQuota:" + name).text, "Team quota · 12 used");
            const texts = collectTexts(find("cliproxyapiAccount:" + name));
            for (const wanted of ["P3", "W2", "9 ok / 3 err", "12 recent"])
                verify(texts.indexOf(wanted) >= 0, wanted + " in " + JSON.stringify(texts));
        }

        // Every way the MC can phrase an account's quota, as its account line shows it.
        function test_an_account_quota_is_read_from_its_display_fields_data() {
            return [
                { tag: "used of limit", quota: { label: "Team quota", used: 12, limit: 100 }, want: "Team quota · 12 used of 100" },
                { tag: "used of total", quota: { label: "Team quota", used: 12, total: 250 }, want: "Team quota · 12 used of 250" },
                { tag: "limit over total", quota: { label: "Team quota", used: 12, limit: 100, total: 250 }, want: "Team quota · 12 used of 100" },
                { tag: "used alone", quota: { label: "Team quota", used: 12 }, want: "Team quota · 12 used" },
                { tag: "remaining", quota: { label: "Team quota", remaining: 40 }, want: "Team quota · 40 left" },
                { tag: "percent", quota: { label: "Team quota", percent: 30 }, want: "Team quota · 30% used" },
                { tag: "percentage", quota: { label: "Team quota", percentage: 30 }, want: "Team quota · 30% used" },
                { tag: "empty", quota: {}, want: "" },
                { tag: "missing", quota: undefined, want: "" }
            ];
        }

        function test_an_account_quota_is_read_from_its_display_fields(row) {
            const name = "quota.json";
            const account = { id: name, name: name, provider: "claude", status: "active", disabled: false, unavailable: false };
            if (row.quota !== undefined)
                account.quota = row.quota;
            plugin.publish("accounts", { accounts: [account], signIn: null });
            tryVerify(() => find("cliproxyapiQuota:" + name) !== null);
            compare(find("cliproxyapiQuota:" + name).text, row.want);
            compare(find("cliproxyapiQuota:" + name).visible, row.want.length > 0);
        }

        function test_an_openai_compatible_key_shows_its_group_field() {
            plugin.publish("status", test.status({
                keyProviders: [
                    {
                        id: "claude",
                        label: "Claude"
                    },
                    {
                        id: "openai-compatibility",
                        label: "OpenAI-compatible"
                    }
                ]
            }));
            tryVerify(() => find("cliproxyapiKeyProvider") !== null);
            verify(!find("cliproxyapiKeyGroup").visible);
            find("cliproxyapiKeyProvider").currentIndex = 1;
            tryVerify(() => find("cliproxyapiKeyGroup").visible);
            find("cliproxyapiKeyValue").text = "sk-new";
            find("cliproxyapiKeyGroup").text = "team";
            mouseClick(find("cliproxyapiAddKey"));
            compare(asked(), [
                {
                    method: "addKey",
                    input: {
                        provider: "openai-compatibility",
                        apiKey: "sk-new",
                        baseUrl: "",
                        groupName: "team"
                    }
                }
            ]);
            compare(find("cliproxyapiKeyValue").text, "");
        }

        function test_an_openai_compatible_key_group_sends_its_priority_and_models() {
            plugin.publish("status", test.status({
                keyProviders: [
                    { id: "claude", label: "Claude" },
                    { id: "openai-compatibility", label: "OpenAI-compatible" }
                ]
            }));
            tryVerify(() => find("cliproxyapiKeyProvider") !== null);
            verify(!find("cliproxyapiKeyPriority").visible);
            verify(!find("cliproxyapiKeyModels").visible);
            find("cliproxyapiKeyProvider").currentIndex = 1;
            tryVerify(() => find("cliproxyapiKeyPriority").visible && find("cliproxyapiKeyModels").visible);
            find("cliproxyapiKeyValue").text = "sk-group";
            find("cliproxyapiKeyGroup").text = "Team";
            find("cliproxyapiKeyPriority").text = "7";
            find("cliproxyapiKeyModels").text = "gpt-5=latest, gpt-4o";
            mouseClick(find("cliproxyapiAddKey"));
            compare(asked(), [
                {
                    method: "addKey",
                    input: {
                        provider: "openai-compatibility",
                        apiKey: "sk-group",
                        baseUrl: "",
                        groupName: "Team",
                        priority: 7,
                        models: [{ name: "gpt-5", alias: "latest" }, { name: "gpt-4o" }]
                    }
                }
            ]);
            compare(find("cliproxyapiKeyPriority").text, "");
            compare(find("cliproxyapiKeyModels").text, "");
        }

        function test_a_priority_that_is_not_a_whole_number_is_left_to_the_mc() {
            plugin.publish("status", test.status({
                keyProviders: [{ id: "openai-compatibility", label: "OpenAI-compatible" }]
            }));
            tryVerify(() => find("cliproxyapiKeyPriority").visible);
            plugin.refusal = "Priority is a whole number.";
            find("cliproxyapiKeyValue").text = "sk-group";
            find("cliproxyapiKeyPriority").text = "high";
            mouseClick(find("cliproxyapiAddKey"));
            compare(asked()[0].input.priority, "high");
            tryVerify(() => find("cliproxyapiProblem").text === "Priority is a whole number.");
            // What was typed stays to be corrected.
            compare(find("cliproxyapiKeyValue").text, "sk-group");
        }

        function test_a_key_is_headed_by_the_mc_family_label() {
            plugin.publish("status", test.status({
                keyProviders: [{ id: "meta", label: "Meta / Muse" }]
            }));
            plugin.publish("keys", {
                keys: [{ provider: "meta", id: "m1", masked: "sk-t…mnop", baseUrl: "https://api.example.com" }]
            });
            tryVerify(() => find("cliproxyapiKey:meta:0") !== null);
            compare(find("cliproxyapiKey:meta:0").children[1].children[0].text, "Meta / Muse · sk-t…mnop · https://api.example.com");
        }

        function test_a_standalone_provider_is_added_from_the_page() {
            // claude and codex have rows; the rest can be added.
            tryVerify(() => find("cliproxyapiStandaloneProvider") !== null);
            compare(find("cliproxyapiStandaloneProvider").model, ["Gemini", "OpenCode", "Pi", "Kimi", "Qwen"]);
            find("cliproxyapiStandaloneProvider").currentIndex = 1;
            mouseClick(find("cliproxyapiAddStandalone"));
            compare(asked(), [{ method: "addInstance", input: { name: "opencode" } }]);
        }

        function test_a_standalone_pick_follows_its_provider_and_is_never_sent_as_another() {
            const row = name => ({ name: name, instanceId: "plugin_cliproxyapi_" + name, label: name + " via CLIProxyAPI", state: "added" });
            tryVerify(() => find("cliproxyapiStandaloneProvider") !== null);
            const select = find("cliproxyapiStandaloneProvider");
            const add = find("cliproxyapiAddStandalone");
            // The user picks Pi with the keyboard, as the control itself picks: assigning
            // currentIndex here would break the Select's index binding.
            select.box.forceActiveFocus();
            keyClick(Qt.Key_Down);
            keyClick(Qt.Key_Down);
            compare(select.currentText, "Pi");

            // Gemini gets a row elsewhere: the list shifts, the pick stays on Pi.
            plugin.publish("status", test.status({ instances: ["claude", "codex", "gemini"].map(row) }));
            compare(select.model, ["OpenCode", "Pi", "Kimi", "Qwen"]);
            compare(select.currentText, "Pi");
            mouseClick(add);
            compare(asked(), [{ method: "addInstance", input: { name: "pi" } }]);

            // Pi is added: nothing is chosen, and Add sends nothing.
            plugin.publish("status", test.status({ instances: ["claude", "codex", "gemini", "pi"].map(row) }));
            compare(select.model, ["OpenCode", "Kimi", "Qwen"]);
            compare(select.currentIndex, -1);
            verify(!add.enabled);
            mouseClick(add);
            compare(asked().length, 1);

            // The next pick is sent as picked.
            select.box.forceActiveFocus();
            keyClick(Qt.Key_Down);
            keyClick(Qt.Key_Down);
            keyClick(Qt.Key_Down);
            compare(select.currentText, "Qwen");
            mouseClick(add);
            compare(asked()[1], { method: "addInstance", input: { name: "qwen" } });
        }

        function test_takeover_is_limited_to_the_chosen_providers() {
            plugin.publish("status", test.status({ takeOverProviders: ["claude", "codex"] }));
            tryVerify(() => find("cliproxyapiTakeOver:claude").variant === "soft");
            compare(find("cliproxyapiTakeOver:qwen").variant, "ghost");
            mouseClick(find("cliproxyapiTakeOver:claude"));
            mouseClick(find("cliproxyapiTakeOver:qwen"));
            compare(asked(), [
                { method: "setTakeOver", input: { providers: ["codex"] } },
                { method: "setTakeOver", input: { providers: ["claude", "codex", "qwen"] } }
            ]);
        }

        function test_a_taken_over_row_names_its_local_instance() {
            plugin.publish("status", test.status({
                takeOverLocalProviders: true,
                takeOverProviders: ["qwen", "gemini"],
                instances: [
                    { name: "claude", instanceId: "plugin_cliproxyapi_claude", label: "Claude via CLIProxyAPI", state: "added" },
                    { name: "gemini", instanceId: "gemini-local", localInstanceId: "gemini-local", label: "Gemini CLI", state: "routed" },
                    { name: "qwen", instanceId: "qwen", localInstanceId: "qwen", label: "Qwen via CLIProxyAPI", state: "not_installed" }
                ]
            }));
            tryVerify(() => find("cliproxyapiInstanceBadge:gemini").text === "Routed");
            compare(find("cliproxyapiInstanceText:gemini").text, "Gemini CLI (gemini-local) · routed through CLIProxyAPI");
            compare(find("cliproxyapiInstanceBadge:qwen").text, "Not installed");
            compare(find("cliproxyapiInstanceText:qwen").text, "Qwen via CLIProxyAPI (qwen) · not installed on this machine");
            compare(find("cliproxyapiInstanceText:claude").text, "Claude via CLIProxyAPI · in Settings › Providers");
            compare(find("cliproxyapiTakeOver:qwen").variant, "soft");
            compare(find("cliproxyapiTakeOver:claude").variant, "ghost");
        }

        function test_new_key_shapes_render_with_their_badges() {
            plugin.publish("keys", {
                keys: [
                    {
                        provider: "gemini",
                        id: "g1",
                        masked: "AIza…xyz",
                        baseUrl: "https://gateway.example",
                        groupName: "team",
                        priority: 3,
                        disabled: false,
                        models: [
                            {
                                name: "gemini-3-flash",
                                alias: "flash"
                            }
                        ]
                    }
                ]
            });
            tryVerify(() => find("cliproxyapiKey:gemini:0") !== null);
            verify(find("cliproxyapiKey:gemini:0").children[1].children[0].text.indexOf("AIza…xyz") >= 0);
            compare(find("cliproxyapiRemoveKey:gemini:g1").text, "Remove");
            plugin.publish("keys", {
                keys: [
                    {
                        provider: "openai-compatibility",
                        id: "oa1",
                        masked: "sk-a…1111",
                        keys: ["sk-a…1111", "sk-b…2222"],
                        name: "team-gateway",
                        baseUrl: "https://gateway.example"
                    }
                ]
            });
            tryVerify(() => find("cliproxyapiKey:openai-compatibility:0") !== null);
            const groupHeadline = find("cliproxyapiKey:openai-compatibility:0").children[1].children[0].text;
            verify(groupHeadline.indexOf("sk-a…1111") >= 0);
            verify(groupHeadline.indexOf("sk-b…2222") >= 0);
            compare(find("cliproxyapiRemoveKey:openai-compatibility:oa1").text, "Remove group (2)");
            mouseClick(find("cliproxyapiRemoveKey:openai-compatibility:oa1"));
            compare(asked(), [
                {
                    method: "removeKey",
                    input: {
                        provider: "openai-compatibility",
                        id: "oa1"
                    }
                }
            ]);
            plugin.calls = [];
            plugin.publish("keys", {
                keys: [
                    {
                        provider: "gemini",
                        id: "g1",
                        masked: "AIza…xyz",
                        baseUrl: "https://gateway.example",
                        groupName: "team",
                        priority: 3,
                        disabled: false,
                        models: [
                            {
                                name: "gemini-3-flash",
                                alias: "flash"
                            }
                        ]
                    }
                ]
            });
            tryVerify(() => find("cliproxyapiKey:gemini:0") !== null);
            mouseClick(find("cliproxyapiRemoveKey:gemini:g1"));
            compare(asked(), [
                {
                    method: "removeKey",
                    input: {
                        provider: "gemini",
                        id: "g1"
                    }
                }
            ]);
        }

        function test_recent_requests_show_and_filter() {
            plugin.publish("requests", {
                summary: {
                    requests: 2,
                    failed: 1,
                    successRate: 50,
                    tokens: 3000,
                    inputTokens: 2000,
                    outputTokens: 1000,
                    reasoningTokens: 0,
                    cachedTokens: 0,
                    avgLatencyMs: 420,
                    p95LatencyMs: 900,
                    avgTtftMs: 120,
                    estimatedCostUsd: 0.02,
                    inFlight: 0
                },
                items: [
                    {
                        id: "r1",
                        provider: "claude",
                        model: "claude-opus-5-5",
                        account: "user@example.com",
                        failed: false,
                        statusCode: 200,
                        latencyMs: 420,
                        ttftMs: 120,
                        tokens: 1500,
                        reasoningEffort: "high",
                        serviceTier: "priority",
                        error: ""
                    },
                    {
                        id: "r2",
                        provider: "codex",
                        model: "gpt-5",
                        account: "user@example.com",
                        failed: true,
                        statusCode: 429,
                        latencyMs: 900,
                        ttftMs: null,
                        tokens: 1500,
                        reasoningEffort: "",
                        serviceTier: "",
                        errorCode: "rate_limited",
                        error: "rate limited\nretry after 60s"
                    }
                ]
            });
            tryVerify(() => find("cliproxyapiRequest:r1") !== null);
            verify(find("cliproxyapiRequest:r2") !== null);
            verify(find("cliproxyapiRequest:r1").visible);
            // The proxy's error code shows beside a failed request, and nothing beside a good one.
            compare(find("cliproxyapiRequestCode:r2").text, "rate_limited");
            verify(find("cliproxyapiRequestCode:r2").visible);
            verify(!find("cliproxyapiRequestCode:r1").visible);
            mouseClick(find("cliproxyapiRequestsFailed"));
            tryVerify(() => find("cliproxyapiRequest:r1") === null);
            verify(find("cliproxyapiRequest:r2") !== null);
            verify(find("cliproxyapiRequest:r2").children[0].children[2].text.indexOf("\n") < 0);
        }

        function test_the_add_key_form_ends_at_one_right_edge_at_any_width() {
            for (const width of [900, 540]) {
                loader.width = width;
                waitForRendering(loader.item);
                const right = name => {
                    const item = find(name);
                    return item.mapToItem(null, item.width, 0).x;
                };
                const edge = right("cliproxyapiKeyBase");
                compare(right("cliproxyapiAddKey"), edge, "the button ends where the Base URL does at " + width);
                verify(right("cliproxyapiKeyValue") < right("cliproxyapiAddKey"));
            }
            loader.width = test.width;
        }

        function test_the_log_filter_narrows_the_console() {
            plugin.publish("logs", {
                lines: ["GET /v1/models 200", "POST /v1/messages 429"]
            });
            tryVerify(() => find("cliproxyapiLog").text.indexOf("GET /v1/models 200") >= 0);
            find("cliproxyapiLogFilter").text = "429";
            tryVerify(() => find("cliproxyapiLog").text.indexOf("GET /v1/models 200") < 0);
            compare(find("cliproxyapiLog").text, "POST /v1/messages 429");
            find("cliproxyapiLogFilter").text = "";
            tryVerify(() => find("cliproxyapiLog").text.indexOf("GET /v1/models 200") >= 0);
        }

        function test_usage_chart_shows_daily_requests_and_failures() {
            const chart = find("cliproxyapiUsageChart");
            verify(chart !== null);
            verify(chart.visible);

            plugin.publish("usage", {
                rows: [
                    {
                        day: "2026-11-18",
                        account: "alice@example.com",
                        model: "claude-sonnet-4",
                        requests: 3,
                        failed: 1,
                        totalTokens: 1200
                    },
                    {
                        day: "2026-11-19",
                        account: "alice@example.com",
                        model: "claude-sonnet-4",
                        requests: 5,
                        failed: 1,
                        totalTokens: 2500
                    },
                    {
                        day: "2026-11-19",
                        account: "bob@example.com",
                        model: "gpt-5",
                        requests: 2,
                        failed: 1,
                        totalTokens: 800
                    }
                ]
            });

            tryVerify(() => chart.visible);
            compare(loader.item.usageChartDays, ["11-18", "11-19"]);
            compare(loader.item.usageChartRequests, [3, 7]);
            compare(loader.item.usageChartFailed, [1, 2]);

            plugin.publish("usage", { rows: [] });
            tryVerify(() => !chart.visible);
        }

        function test_kpi_strip_reflects_accounts_usage_and_latency() {
            verify(find("cliproxyapiKpiStrip") !== null);
            compare(find("cliproxyapiKpiAccounts").value, "1/1");

            plugin.publish("accounts", {
                accounts: [
                    { name: "claude-a.json", provider: "claude", email: "a@example.com", status: "active", disabled: false },
                    { name: "codex-b.json", provider: "codex", email: "b@example.com", status: "disabled", disabled: true }
                ]
            });
            plugin.publish("usage", {
                rows: [
                    {
                        day: "2026-11-19",
                        account: "a@example.com",
                        model: "claude-sonnet-4",
                        requests: 10,
                        failed: 2,
                        totalTokens: 12500
                    }
                ]
            });
            plugin.publish("requests", {
                summary: { avgLatencyMs: 500, p95LatencyMs: 600 },
                items: [
                    { id: "r1", provider: "claude", model: "claude-sonnet-4", account: "a@example.com", failed: false, statusCode: 200, latencyMs: 400, ttftMs: 100, tokens: 500, error: "" },
                    { id: "r2", provider: "claude", model: "claude-sonnet-4", account: "a@example.com", failed: false, statusCode: 200, latencyMs: 600, ttftMs: 140, tokens: 700, error: "" }
                ]
            });

            tryVerify(() => find("cliproxyapiKpiAccounts").value === "1/2");
            compare(find("cliproxyapiKpiRequests").value, "10 · 80%");
            compare(find("cliproxyapiKpiTokens").value, "12.5k");
            compare(find("cliproxyapiKpiLatency").value, "500 ms");
        }

        function test_takeover_route_states_render_badges_and_messages() {
            plugin.publish("status", test.status({
                takeOverLocalProviders: true,
                instances: [
                    { name: "claude", label: "Claude", state: "routed", message: null },
                    { name: "codex", label: "Codex", state: "conflict", message: "Routed by another plugin" },
                    { name: "gemini", label: "Gemini", state: "not_installed", message: null },
                    { name: "opencode", label: "OpenCode", state: "disabled", message: null }
                ]
            }));

            tryVerify(() => find("cliproxyapiInstanceBadge:claude").text === "Routed");
            compare(find("cliproxyapiInstanceText:claude").text, "Claude · routed through CLIProxyAPI");
            compare(find("cliproxyapiInstanceBadge:codex").text, "Conflict");
            compare(find("cliproxyapiInstanceText:codex").text, "Codex · route conflict: Routed by another plugin");
            compare(find("cliproxyapiInstanceBadge:gemini").text, "Not installed");
            compare(find("cliproxyapiInstanceBadge:opencode").text, "Disabled");
        }

        function test_account_refresh_and_cooldown_reset_without_auth_index() {
            plugin.publish("accounts", {
                accounts: [
                    {
                        name: "kimi-a.json",
                        provider: "kimi",
                        email: "k@example.com",
                        status: "active",
                        disabled: false,
                        unavailable: true
                    }
                ],
                signIn: null
            });

            tryVerify(() => find("cliproxyapiRefreshAccount:kimi-a.json") !== null);
            mouseClick(find("cliproxyapiRefreshAccount:kimi-a.json"));
            mouseClick(find("cliproxyapiResetCooldown:kimi-a.json"));

            compare(asked(), [
                { method: "refreshAccount", input: { name: "kimi-a.json" } },
                { method: "resetCooldown", input: { name: "kimi-a.json" } }
            ]);
        }

        function test_kpi_tokens_sub_falls_back_to_7d_usage_cost_when_live_requests_empty() {
            plugin.publish("requests", {
                items: [],
                summary: {
                    requests: 0,
                    failed: 0,
                    successRate: null,
                    tokens: 0,
                    cachedTokens: 0,
                    estimatedCostUsd: 0,
                    inFlight: 0
                }
            });
            plugin.publish("usage", {
                rows: [
                    {
                        day: "2026-12-16",
                        account: "a",
                        model: "claude-opus-4-6",
                        requests: 5,
                        failed: 0,
                        totalTokens: 10000,
                        cachedTokens: 2000,
                        estimatedCostUsd: 0.42
                    },
                    {
                        day: "2026-12-17",
                        account: "b",
                        model: "gpt-5.4",
                        requests: 3,
                        failed: 0,
                        totalTokens: 5000,
                        cachedTokens: 1000,
                        estimatedCostUsd: 0.58
                    }
                ]
            });

            tryVerify(() => loader.item.kpiTokensSub.indexOf("$1.00") >= 0);
            compare(loader.item.kpiTotalTokens, 15000);
            verify(loader.item.kpiTokensSub.indexOf("3.0k cached") >= 0);
            verify(loader.item.kpiTokensSub.indexOf("no cost tracked") < 0);
        }

        function test_environment_select_resyncs_after_user_activation_and_disconnect() {
            Shell.state.mcPlugins = {
                environments: [
                    { id: "local", label: "Local" },
                    { id: "remote-a", label: "Remote A" },
                    { id: "remote-b", label: "Remote B" }
                ]
            };
            plugin.environments = ["local", "remote-a"];
            const envSelect = find("cliproxyapiEnvironmentSelect");
            verify(envSelect !== null);
            compare(envSelect.currentIndex, 0);

            // Simulate user picking "remote-a" (which breaks declarative currentIndex binding).
            envSelect.currentIndex = 1;
            envSelect.activated(1);
            compare(loader.item.environment, "remote-a");
            compare(envSelect.currentIndex, 1);

            // Label-only update to Shell.state.mcPlugins.environments re-evaluates model
            // without firing plugin.onEnvironmentsChanged; currentIndex must stay on "remote-a".
            Shell.state.mcPlugins = {
                environments: [
                    { id: "local", label: "This Machine" },
                    { id: "remote-a", label: "Remote A (Renamed)" },
                    { id: "remote-b", label: "Remote B" }
                ]
            };
            compare(loader.item.environment, "remote-a");
            compare(envSelect.currentIndex, 1);

            // Programmatic fallback when "remote-a" disconnects must resync the dropdown.
            plugin.environments = ["local", "remote-b"];
            compare(loader.item.environment, "local");
            compare(envSelect.currentIndex, 0);
        }

        function test_key_provider_select_preserves_selection_across_status_pushes() {
            const initialProviders = [
                { id: "claude", label: "Claude" },
                { id: "openai-compatibility", label: "OpenAI-compatible" }
            ];
            plugin.publish("status", test.status({
                inFlight: 0,
                keyProviders: initialProviders
            }));
            tryVerify(() => find("cliproxyapiKeyProvider") !== null);

            const select = find("cliproxyapiKeyProvider");
            select.currentIndex = 1;
            tryVerify(() => find("cliproxyapiKeyGroup").visible);

            // Live status push with unchanged keyProviders must NOT reset selection to index 0.
            plugin.publish("status", test.status({
                inFlight: 3,
                keyProviders: [
                    { id: "claude", label: "Claude" },
                    { id: "openai-compatibility", label: "OpenAI-compatible" }
                ]
            }));
            compare(select.currentIndex, 1);
            compare(loader.item.selectedKeyProviderId, "openai-compatibility");
            verify(find("cliproxyapiKeyGroup").visible);

            // Reordered/expanded keyProviders must keep the previously selected provider id.
            plugin.publish("status", test.status({
                inFlight: 1,
                keyProviders: [
                    { id: "claude", label: "Claude" },
                    { id: "gemini", label: "Gemini" },
                    { id: "openai-compatibility", label: "OpenAI-compatible" }
                ]
            }));
            compare(select.currentIndex, 2);
            compare(loader.item.selectedKeyProviderId, "openai-compatibility");
            verify(find("cliproxyapiKeyGroup").visible);

            // Removing the selected provider falls back cleanly to index 0.
            plugin.publish("status", test.status({
                inFlight: 0,
                keyProviders: [
                    { id: "claude", label: "Claude" },
                    { id: "codex", label: "Codex" }
                ]
            }));
            compare(select.currentIndex, 0);
            compare(loader.item.selectedKeyProviderId, "claude");
        }
    }
}
