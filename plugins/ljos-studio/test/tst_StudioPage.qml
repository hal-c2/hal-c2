// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     plugins/ljos-studio/test/tst_StudioPage.qml
// and with Qt 6, with QT_QPA_PLATFORM=offscreen:
//   "$(qmake6 -query QT_INSTALL_BINS)/qmltestrunner" -import apps/desktop/shell/tests/imports -import packages/qml \
//     -input plugins/ljos-studio/test/tst_StudioPage.qml
import QtQuick
import QtTest
import "../ui" as Parts

// A TestCase is never visible, so what it clicks lives beside it.
Item {
    id: test

    // The page has a `plugin` of its own, which hides the id below.
    readonly property QtObject host: plugin

    width: 900
    height: 1400

    readonly property string install: "Install Ljós Studio on this machine: run mise run install in a Ljós Studio checkout."

    function status(installed) {
        return {
            studio: installed ? "/usr/bin/studio" : null,
            ljos: installed ? "/usr/bin/ljos" : null,
            host: "atlas",
            install: installed ? null : test.install
        };
    }

    function overview(installed) {
        return {
            project: {
                id: "p-site",
                title: "site",
                root: "/work/site"
            },
            status: test.status(installed),
            tokens: {
                file: "DESIGN.md",
                tokensCss: false,
                more: false,
                groups: [
                    {
                        group: "Colors",
                        tokens: [
                            {
                                name: "Colors.primary",
                                values: [
                                    {
                                        label: "Light",
                                        value: "#4f46e5"
                                    }
                                ]
                            }
                        ]
                    },
                    {
                        group: "Spacing",
                        tokens: [
                            {
                                name: "Spacing.md",
                                values: [
                                    {
                                        label: "Value",
                                        value: "16"
                                    }
                                ]
                            }
                        ]
                    }
                ]
            },
            exports: [
                {
                    target: "pdf",
                    path: "build/pdf",
                    entry: "Main.qml",
                    at: Date.UTC(2026, 11, 6),
                    files: 1,
                    deck: "deck.pdf",
                    slides: 2
                }
            ],
            documents: installed ? ["Main.qml", "Deck.qml"] : [],
            pins: installed ? [
                {
                    id: "c1",
                    doc: "Main.qml",
                    line: 12,
                    type: "Text",
                    text: "Make the title larger",
                    author: "Ada",
                    replies: 1,
                    resolved: false,
                    orphaned: false
                },
                {
                    id: "c2",
                    doc: "Main.qml",
                    line: 30,
                    type: null,
                    text: "Darker footer",
                    author: null,
                    replies: 0,
                    resolved: true,
                    orphaned: false
                }
            ] : [],
            openPins: installed ? 1 : 0,
            problem: installed ? null : "Ljós Studio is not installed on atlas. " + test.install
        };
    }

    // The plugin object a page gets, with the MC part faked: each method answers
    // from `answers`, each call is recorded, `refusals` refuses a method.
    QtObject {
        id: plugin

        property var environments: ["local"]
        property var calls: []
        property bool installed: true
        property var refusals: ({})

        function answer(method) {
            switch (method) {
            case "status":
                return test.status(installed);
            case "projects":
                return [
                    {
                        id: "p-site",
                        title: "site",
                        root: "/work/site"
                    },
                    {
                        id: "p-api",
                        title: "api",
                        root: "/work/api"
                    }
                ];
            case "overview":
                return test.overview(installed);
            case "handPins":
                return {
                    threadId: "t-9",
                    pins: 1
                };
            case "exportDeck":
                return {
                    path: "build/pptx/deck.pptx",
                    slides: 2,
                    bytes: 1234,
                    host: "atlas"
                };
            case "open":
                return {
                    host: "atlas"
                };
            }
            return null;
        }

        function call(method, input, callback, environment) {
            calls = calls.concat([
                {
                    method: method,
                    input: input
                }
            ]);
            if (refusals[method])
                callback(null, refusals[method]);
            else
                callback(answer(method), null);
        }
    }

    Loader {
        id: loader

        width: test.width
        height: test.height

        active: false
        sourceComponent: Parts.StudioPage {
            plugin: test.host
        }
    }

    TestCase {
        name: "StudioPage"
        when: windowShown

        function find(name) {
            return findChild(loader.item, name);
        }

        function asked(method) {
            return plugin.calls.filter(each => each.method === method);
        }

        function load() {
            plugin.calls = [];
            loader.active = false;
            loader.active = true;
            tryVerify(() => loader.status === Loader.Ready && loader.item.overview !== null);
            waitForRendering(loader.item);
        }

        function init() {
            plugin.environments = ["local"];
            plugin.installed = true;
            plugin.refusals = {};
            load();
        }

        function test_the_page_shows_the_first_projects_tokens_pins_and_exports() {
            compare(asked("overview")[0].input, {
                projectId: "p-site"
            });
            compare(find("studioPinsHeading").text, "Comment pins (1 open of 2)");
            compare(find("studioPinText:c1").text, "Make the title larger");
            compare(find("studioPinWhere:c1").text, "Main.qml · line 12 · Text");
            compare(find("studioPinState:c1").text, "open · by Ada · 1 reply");
            compare(find("studioPinState:c2").text, "resolved");
            compare(find("studioTokenValues:Colors.primary").text, "#4f46e5");
            compare(find("studioTokenValues:Spacing.md").text, "16");
            compare(find("studioExportLine:build/pdf").text, "pdf · Main.qml · 2 slides · 2026-12-06");
            verify(!find("studioInstall").visible);
        }

        function test_a_colour_token_shows_a_swatch_of_its_colour() {
            const swatch = find("studioSwatch:Colors.primary");
            verify(swatch.visible);
            verify(Qt.colorEqual(swatch.color, "#4f46e5"));
            verify(!find("studioSwatch:Spacing.md").visible);
        }

        function test_the_open_button_names_the_mcs_machine() {
            compare(find("studioOpen").text, "Open in Studio on atlas");
            mouseClick(find("studioOpen"));
            compare(asked("open")[0].input, {
                projectId: "p-site"
            });
            compare(find("studioNotice").text, "Studio opened on atlas.");
        }

        function test_handing_the_pins_starts_a_thread() {
            compare(find("studioHandPins").text, "Hand the open pin to an agent");
            mouseClick(find("studioHandPins"));
            compare(asked("handPins")[0].input, {
                projectId: "p-site"
            });
            compare(find("studioNotice").text, "Handed 1 pin to a new thread.");
        }

        function test_exporting_a_deck_says_where_it_went_and_reads_the_exports_again() {
            const before = asked("overview").length;
            const format = find("studioDeckFormat");
            format.currentIndex = 1;
            format.activated(1);
            mouseClick(find("studioExportDeck"));
            compare(asked("exportDeck")[0].input, {
                projectId: "p-site",
                entry: "Main.qml",
                format: "pptx"
            });
            compare(find("studioNotice").text, "Wrote build/pptx/deck.pptx (2 slides) on atlas.");
            compare(asked("overview").length, before + 1);
        }

        function test_a_refusal_is_shown_as_the_mc_says_it() {
            plugin.refusals = {
                open: "atlas has no display to open Studio's window on."
            };
            mouseClick(find("studioOpen"));
            compare(find("studioRefusal").text, "atlas has no display to open Studio's window on.");
            verify(!find("studioNotice").visible);
        }

        function test_choosing_another_project_reads_it() {
            const project = find("studioProject");
            project.currentIndex = 1;
            project.activated(1);
            compare(asked("overview").pop().input, {
                projectId: "p-api"
            });
        }

        function test_without_studio_the_page_shows_how_to_install_it_instead() {
            plugin.installed = false;
            load();
            const install = find("studioInstall");
            verify(install.visible);
            compare(install.text, "Ljós Studio is not installed on atlas. " + test.install);
            verify(!find("studioActions").visible);
            verify(!find("studioPinsHeading").visible);
            verify(!find("studioProblem").visible);
            // The tokens and exports are read from the folder all the same.
            compare(find("studioTokenValues:Colors.primary").text, "#4f46e5");
        }
    }
}
