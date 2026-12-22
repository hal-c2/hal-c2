// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     plugins/memory/test/tst_MemoryPage.qml
// and with Qt 6, with QT_QPA_PLATFORM=offscreen:
//   "$(qmake6 -query QT_INSTALL_BINS)/qmltestrunner" -import apps/desktop/shell/tests/imports -import packages/qml \
//     -input plugins/memory/test/tst_MemoryPage.qml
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

    function summary(extra) {
        return Object.assign({
            revision: 3,
            scopes: [
                {
                    key: "user",
                    title: "You",
                    kind: "user",
                    entities: 0,
                    observations: 0,
                    relations: 0
                },
                {
                    key: "git:github.com/acme/api",
                    title: "acme/api",
                    kind: "repository",
                    entities: 2,
                    observations: 2,
                    relations: 1
                }
            ],
            pending: [
                {
                    id: "p1",
                    scope: "git:github.com/acme/api",
                    title: "acme/api",
                    op: "create",
                    input: {
                        entities: [
                            {
                                name: "auth-service",
                                type: "service",
                                observations: ["Tokens last a day"]
                            }
                        ]
                    },
                    by: {
                        threadId: "t1",
                        threadTitle: "Auth",
                        provider: "codex",
                        model: "gpt-5.4",
                        tier: "untrusted-external"
                    },
                    reason: "the conversation called WebFetch",
                    at: "2026-12-01T10:00:00Z"
                }
            ],
            held: null,
            unsaved: null
        }, extra ?? {});
    }

    readonly property var scopeView: ({
            key: "git:github.com/acme/api",
            title: "acme/api",
            entities: [
                {
                    name: "auth-service",
                    type: "service",
                    observations: [
                        {
                            id: "o1",
                            content: "Issues JWTs",
                            tier: "agent",
                            threadId: "t1",
                            threadTitle: "Auth",
                            provider: "codex",
                            model: "gpt-5.4",
                            at: "2026-11-30T09:00:00Z"
                        }
                    ]
                },
                {
                    name: "billing",
                    type: "service",
                    observations: [
                        {
                            id: "o2",
                            content: "Bills monthly",
                            tier: "human-approved",
                            at: "2026-11-29T09:00:00Z",
                            editedAt: "2026-11-30T12:00:00Z"
                        }
                    ]
                }
            ],
            relations: [
                {
                    from: "billing",
                    type: "calls",
                    to: "auth-service"
                }
            ]
        })

    // The plugin object a page gets, with the MC part faked: `scope` answers
    // `scopeView`, every other call `answer`, each call is recorded, `refusal`
    // refuses it.
    QtObject {
        id: plugin

        property var environments: ["local"]
        property var watchers: ({})
        property var calls: []
        property string refusal: ""
        property var answer: ({})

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
            if (refusal)
                callback(null, refusal);
            else
                callback(method === "scope" ? test.scopeView : answer, null);
        }

        function publish(topic, value) {
            watchers["local/" + topic](value);
        }
    }

    Loader {
        id: loader

        width: test.width
        height: test.height

        active: false
        sourceComponent: Parts.MemoryPage {
            plugin: test.host
        }
    }

    TestCase {
        name: "MemoryPage"
        when: windowShown

        function find(name) {
            return findChild(loader.item, name);
        }

        function asked() {
            return plugin.calls.filter(each => each.method !== "scope");
        }

        function opens() {
            return plugin.calls.filter(each => each.method === "scope").length;
        }

        function openApi() {
            mouseClick(find("memoryOpen:git:github.com/acme/api"));
            tryVerify(() => find("memoryFact:o1") !== null);
            waitForRendering(loader.item);
        }

        function init() {
            plugin.watchers = {};
            plugin.calls = [];
            plugin.refusal = "";
            plugin.answer = {};
            plugin.environments = ["local"];
            loader.active = false;
            loader.active = true;
            tryVerify(() => loader.status === Loader.Ready && plugin.watchers["local/memory"] !== undefined);
            plugin.publish("memory", test.summary());
            waitForRendering(loader.item);
        }

        function test_the_page_lists_each_scope_and_what_waits_for_the_user() {
            compare(find("memoryScopeSize:user").text, "yours, read in every project · 0 entities · 0 facts");
            compare(find("memoryScopeSize:git:github.com/acme/api").text, "repository, shared by every clone · 2 entities · 2 facts");
            compare(find("memoryProposalChange:p1").text, "Remember auth-service: Tokens last a day");
            compare(find("memoryProposalFrom:p1").text, "In acme/api · by Auth on codex · 2026-12-01");
            compare(find("memoryProposalReason:p1").text, "Waiting because the conversation called WebFetch.");
            verify(!find("memoryHeld").visible);
        }

        function test_the_user_approves_or_rejects_a_proposal() {
            mouseClick(find("memoryApprove:p1"));
            mouseClick(find("memoryReject:p1"));
            compare(asked(), [
                {
                    method: "approve",
                    input: {
                        id: "p1"
                    }
                },
                {
                    method: "reject",
                    input: {
                        id: "p1"
                    }
                }
            ]);
            plugin.publish("memory", test.summary({
                pending: []
            }));
            tryVerify(() => find("memoryProposal:p1") === null);
        }

        function test_an_open_scope_shows_where_each_fact_came_from() {
            openApi();
            compare(find("memoryFactText:o1").text, "Issues JWTs");
            compare(find("memoryFactFrom:o1").text, "by Auth on codex · written by an agent · 2026-11-30");
            compare(find("memoryFactFrom:o2").text, "by you · approved by you · 2026-11-30 · edited");
            verify(find("memoryRelation:billing:calls:auth-service") !== null);
            // Opened again, it closes.
            mouseClick(find("memoryOpen:git:github.com/acme/api"));
            tryVerify(() => find("memoryFact:o1") === null);
        }

        function test_a_change_to_memory_reads_the_open_scope_again() {
            openApi();
            compare(opens(), 1);
            plugin.publish("memory", test.summary({
                revision: 4
            }));
            compare(opens(), 2);
            // A scope that is gone closes.
            plugin.publish("memory", test.summary({
                revision: 5,
                scopes: [test.summary().scopes[0]]
            }));
            tryVerify(() => find("memoryFact:o1") === null);
            compare(opens(), 2);
        }

        function test_the_user_edits_a_fact_or_cancels() {
            openApi();
            mouseClick(find("memoryEdit:o1"));
            verify(find("memoryEditor:o1").visible);
            compare(find("memoryEditor:o1").text, "Issues JWTs");
            mouseClick(find("memoryCancelEdit:o1"));
            verify(!find("memoryEditor:o1").visible);
            compare(asked(), []);
            mouseClick(find("memoryEdit:o1"));
            find("memoryEditor:o1").text = "Issues JWTs signed with RS256";
            mouseClick(find("memorySave:o1"));
            compare(asked(), [
                {
                    method: "edit",
                    input: {
                        key: "git:github.com/acme/api",
                        id: "o1",
                        content: "Issues JWTs signed with RS256"
                    }
                }
            ]);
            verify(!find("memoryEditor:o1").visible);
        }

        function test_the_user_deletes_a_fact_an_entity_and_a_relation() {
            openApi();
            mouseClick(find("memoryDeleteFact:o1"));
            mouseClick(find("memoryDeleteEntity:billing"));
            mouseClick(find("memoryDeleteRelation:billing:calls:auth-service"));
            compare(asked(), [
                {
                    method: "delete",
                    input: {
                        key: "git:github.com/acme/api",
                        observations: ["o1"]
                    }
                },
                {
                    method: "delete",
                    input: {
                        key: "git:github.com/acme/api",
                        entities: ["billing"]
                    }
                },
                {
                    method: "delete",
                    input: {
                        key: "git:github.com/acme/api",
                        relations: [
                            {
                                from: "billing",
                                type: "calls",
                                to: "auth-service"
                            }
                        ]
                    }
                }
            ]);
        }

        function test_the_user_adds_a_fact() {
            openApi();
            verify(!find("memoryAdd").enabled);
            find("memoryAddEntity").text = "deploy";
            find("memoryAddFact").text = "Ships on Tuesdays";
            mouseClick(find("memoryAdd"));
            compare(asked(), [
                {
                    method: "add",
                    input: {
                        key: "git:github.com/acme/api",
                        entity: "deploy",
                        content: "Ships on Tuesdays"
                    }
                }
            ]);
            compare(find("memoryAddFact").text, "");
        }

        function test_forgetting_a_scope_asks_once_more() {
            openApi();
            mouseClick(find("memoryForget:git:github.com/acme/api"));
            verify(find("memoryForgetConfirm:git:github.com/acme/api").visible);
            mouseClick(find("memoryForgetNo:git:github.com/acme/api"));
            verify(!find("memoryForgetConfirm:git:github.com/acme/api").visible);
            compare(asked(), []);
            mouseClick(find("memoryForget:git:github.com/acme/api"));
            mouseClick(find("memoryForgetYes:git:github.com/acme/api"));
            compare(asked(), [
                {
                    method: "forget",
                    input: {
                        key: "git:github.com/acme/api"
                    }
                }
            ]);
        }

        function test_held_memory_is_read_again_or_started_afresh() {
            plugin.publish("memory", test.summary({
                held: "memory.json is not memory.",
                scopes: [test.summary().scopes[0]],
                pending: []
            }));
            verify(find("memoryHeld").visible);
            verify(find("memoryHeldText").text.indexOf("memory.json is not memory.") >= 0);
            mouseClick(find("memoryReadAgain"));
            mouseClick(find("memoryStartAfresh"));
            compare(asked(), [
                {
                    method: "readAgain",
                    input: {}
                },
                {
                    method: "startAfresh",
                    input: {}
                }
            ]);
            plugin.publish("memory", test.summary());
            verify(!find("memoryHeld").visible);
        }

        function test_what_the_user_types_outlives_a_change_to_memory() {
            openApi();
            mouseClick(find("memoryEdit:o1"));
            find("memoryEditor:o1").text = "Issues JWTs signed";
            find("memoryAddEntity").text = "deploy";
            find("memoryAddFact").text = "Ships on";
            const scopes = test.summary().scopes;
            plugin.publish("memory", test.summary({
                revision: 4,
                scopes: [scopes[0], Object.assign({}, scopes[1], {
                        observations: 3
                    })]
            }));
            tryVerify(() => find("memoryEditor:o1") !== null && find("memoryEditor:o1").visible);
            compare(find("memoryEditor:o1").text, "Issues JWTs signed");
            compare(find("memoryAddEntity").text, "deploy");
            compare(find("memoryAddFact").text, "Ships on");
        }

        function test_a_scope_that_cannot_be_read_says_why() {
            plugin.refusal = "Memory is held: memory.json is not memory.";
            mouseClick(find("memoryOpen:git:github.com/acme/api"));
            compare(find("memoryProblem").text, "Memory is held: memory.json is not memory.");
            verify(find("memoryProblem").visible);
        }

        function test_a_refusal_says_why() {
            plugin.refusal = "memory: no such proposal";
            mouseClick(find("memoryApprove:p1"));
            compare(find("memoryProblem").text, "memory: no such proposal");
            verify(find("memoryProblem").visible);
        }
    }
}
