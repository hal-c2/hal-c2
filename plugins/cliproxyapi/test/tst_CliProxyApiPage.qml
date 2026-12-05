// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop-ljos/shell/tests/imports --import packages/qml \
//     plugins/cliproxyapi/test/tst_CliProxyApiPage.qml
// and with Qt 6, with QT_QPA_PLATFORM=offscreen:
//   "$(qmake6 -query QT_INSTALL_BINS)/qmltestrunner" -import apps/desktop-ljos/shell/tests/imports -import packages/qml \
//     -input plugins/cliproxyapi/test/tst_CliProxyApiPage.qml
import QtQuick
import QtTest

// A TestCase is never visible, so what it clicks lives beside it.
Item {
    id: test

    width: 900
    height: 900

    function status(extra) {
        return Object.assign({
            mode: "managed",
            state: "running",
            message: "",
            pid: 4242,
            restarts: 0,
            output: [],
            version: "8.0.79",
            pinned: "8.0.79",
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

    Loader {
        id: loader

        width: test.width
        height: test.height
    }

    TestCase {
        name: "CliProxyApiPage"
        when: windowShown

        function find(name) {
            return findChild(loader.item, name);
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
            loader.source = "";
            loader.setSource(Qt.resolvedUrl("../ui/CliProxyApiPage.qml"), {
                plugin: plugin
            });
            tryVerify(() => loader.status === Loader.Ready && plugin.watchers["local/logs"] !== undefined);
            waitForRendering(loader.item);
        }

        function test_the_page_shows_what_status_answers() {
            compare(find("cliproxyapiState").text, "Running CLIProxyAPI 8.0.79 at http://127.0.0.1:8317");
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
            compare(find("cliproxyapiState").text, "Running CLIProxyAPI 8.0.79 at http://127.0.0.1:8317");
        }

        function test_an_update_is_noted_not_installed() {
            plugin.publish("status", test.status({
                latest: "8.1.0"
            }));
            verify(find("cliproxyapiUpdate").text.indexOf("CLIProxyAPI 8.1.0 is out") >= 0);
        }

        function test_a_binary_of_the_users_is_not_given_the_pinned_version() {
            plugin.publish("status", test.status({
                version: null,
                binary: "/usr/bin/cli-proxy-api",
                source: "path",
                latest: "8.1.0"
            }));
            compare(find("cliproxyapiState").text, "Running CLIProxyAPI at http://127.0.0.1:8317");
            verify(find("cliproxyapiUpdate").text.indexOf("This plugin downloads 8.0.79") >= 0);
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
            compare(find("cliproxyapiRemoveHubDialog").title, "Remove Team hub?");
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
    }
}
