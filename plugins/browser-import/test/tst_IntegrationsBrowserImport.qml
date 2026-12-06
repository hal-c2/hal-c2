// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop-ljos/shell/tests/imports --import packages/qml \
//     plugins/browser-import/test/tst_IntegrationsBrowserImport.qml
// and with Qt 6, with QT_QPA_PLATFORM=offscreen:
//   "$(qmake6 -query QT_INSTALL_BINS)/qmltestrunner" -import apps/desktop-ljos/shell/tests/imports -import packages/qml \
//     -input plugins/browser-import/test/tst_IntegrationsBrowserImport.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

// Where Settings → Integrations' "Import cookies…" row takes the user in
// each state of the Browser import plugin: its page while it runs, turning
// it on while it is installed but off, and Plugins settings while it is
// nowhere. The desktop scenarios in features/plugins/browser-import.feature
// stay @backlog; this is the test that proves them.
Item {
    id: test

    // Tall enough that the row, last on the page, is on screen to click.
    width: 1000
    height: 3000

    Loader {
        id: loader

        width: test.width
        height: test.height
    }

    TestCase {
        name: "IntegrationsBrowserImport"
        when: windowShown

        function find(name) {
            return findChild(loader.item, name);
        }

        function navigated() {
            return Shell.dispatchedActions.filter(each => each.action === "tabs.select" || each.action === "settings.navigate");
        }

        function open(mcPlugins) {
            Shell.reset();
            Shell.state = Object.assign({}, Shell.state, {
                mcPlugins: mcPlugins
            });
            loader.source = "";
            loader.setSource(Qt.resolvedUrl("../../../packages/qml/HalC2/Bricks/IntegrationsSettings.qml"));
            tryVerify(() => loader.status === Loader.Ready && find("browserImportOpen") !== null);
            waitForRendering(loader.item);
        }

        function test_the_running_plugins_page_opens() {
            open({
                pages: [
                    {
                        key: "plugin:local/browser-import/import",
                        pluginId: "browser-import"
                    }
                ],
                environments: [
                    {
                        id: "local",
                        plugins: [
                            {
                                id: "browser-import",
                                environment: "local"
                            }
                        ]
                    }
                ]
            });
            mouseClick(find("browserImportOpen"));
            compare(navigated(), [
                {
                    action: "tabs.select",
                    payload: {
                        key: "plugin:local/browser-import/import"
                    }
                }
            ]);
        }

        function test_the_installed_but_off_plugin_opens_in_plugins_settings() {
            open({
                pages: [],
                environments: [
                    {
                        id: "local",
                        plugins: [
                            {
                                id: "browser-import",
                                environment: "local"
                            }
                        ]
                    }
                ]
            });
            mouseClick(find("browserImportOpen"));
            compare(navigated(), [
                {
                    action: "settings.navigate",
                    payload: {
                        to: "/settings/plugin/local/browser-import"
                    }
                }
            ]);
        }

        function test_no_plugin_leads_to_plugins_settings() {
            open({
                pages: [],
                environments: []
            });
            mouseClick(find("browserImportOpen"));
            compare(navigated(), [
                {
                    action: "settings.navigate",
                    payload: {
                        to: "/settings/plugins"
                    }
                }
            ]);
        }
    }
}
