// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     plugins/browser-import/test/tst_BrowserImportPage.qml
// and with Qt 6, with QT_QPA_PLATFORM=offscreen:
//   "$(qmake6 -query QT_INSTALL_BINS)/qmltestrunner" -import apps/desktop/shell/tests/imports -import packages/qml \
//     -input plugins/browser-import/test/tst_BrowserImportPage.qml
import QtQuick
import QtTest
import "../ui" as Parts

// A TestCase is never visible, so what it clicks lives beside it.
Item {
    id: test

    // The page has a `plugin` of its own, which hides the id below.
    readonly property QtObject host: plugin

    width: 800
    height: 700

    // The plugin object a page gets, with the MC part faked: each call is
    // recorded and answered from `answers`, or refused with `refusal`.
    QtObject {
        id: plugin

        property var environments: ["local"]
        property var calls: []
        property string refusal: ""
        property var answers: ({
                "sources": {
                    sources: [
                        {
                            id: "chrome",
                            name: "Chrome",
                            profiles: [],
                            unavailable: "notInstalled"
                        },
                        {
                            id: "firefox",
                            name: "Firefox",
                            profiles: [
                                {
                                    directory: ".mozilla/firefox/a.default",
                                    name: "default",
                                    cookieCount: 42
                                }
                            ]
                        }
                    ]
                },
                "profiles": {
                    profiles: [
                        {
                            id: "default",
                            name: "Default",
                            kind: "persistent"
                        },
                        {
                            id: "incognito",
                            name: "Incognito",
                            kind: "incognito"
                        },
                        {
                            id: "profile-work",
                            name: "Work",
                            kind: "persistent"
                        }
                    ],
                    defaultProfileId: "profile-work"
                },
                "import": {
                    imported: 40,
                    skipped: 2,
                    skippedDomains: ["a.example", "b.example"],
                    targetProfileId: "profile-work"
                }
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
            else
                callback(answers[method] ?? null, null);
        }
    }

    Loader {
        id: loader

        width: test.width
        height: test.height

        active: false
        sourceComponent: Parts.BrowserImportPage {
            plugin: test.host
        }
    }

    TestCase {
        name: "BrowserImportPage"
        when: windowShown

        function find(name) {
            return findChild(loader.item, name);
        }

        function init() {
            plugin.calls = [];
            plugin.refusal = "";
            plugin.environments = ["local"];
            loader.active = false;
            loader.active = true;
            tryVerify(() => loader.status === Loader.Ready && find("browserImportRun") !== null);
            waitForRendering(loader.item);
        }

        function test_the_page_offers_the_browsers_found() {
            verify(plugin.calls.some(each => each.method === "sources"));
            verify(plugin.calls.some(each => each.method === "profiles"));
            compare(find("browserImportSource").displayText, "Firefox");
            verify(find("browserImportSourceProfile").displayText.indexOf("42 cookies") >= 0);
            // Incognito cannot keep cookies, so it is no destination.
            compare(find("browserImportTarget").displayText, "Work");
            verify(find("browserImportRun").enabled);
        }

        function test_an_import_reports_what_it_brought() {
            mouseClick(find("browserImportRun"));
            const asked = plugin.calls.find(each => each.method === "import");
            verify(asked !== undefined);
            compare(asked.input.sourceId, "firefox");
            compare(asked.input.sourceProfileDirectory, ".mozilla/firefox/a.default");
            compare(asked.input.targetProfileId, "profile-work");
            compare(find("browserImportResult").text, "Imported 40 cookies");
            verify(find("browserImportResultDetail").text.indexOf("Added to Work for local.") === 0);
            verify(find("browserImportResultDetail").text.indexOf("2 cookies skipped.") >= 0);
            verify(find("browserImportResultDetail").text.indexOf("a.example and b.example") >= 0);
        }

        function test_a_refusal_is_shown() {
            plugin.refusal = "browser-import was not granted the permission to write cookies into a browser profile (browserProfiles:writeCookies).";
            mouseClick(find("browserImportRun"));
            verify(find("browserImportProblem").text.indexOf("browserProfiles:writeCookies") >= 0);
            verify(find("browserImportProblem").visible);
        }
    }
}
