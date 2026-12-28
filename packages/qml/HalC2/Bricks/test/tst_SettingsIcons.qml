// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_SettingsIcons.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

Item {
    id: test

    width: 700
    height: 900

    Component {
        id: pluginsComponent

        PluginsSettings {
            anchors.fill: parent
        }
    }

    Component {
        id: providersComponent

        ProvidersSettings {
            anchors.fill: parent
        }
    }

    TestCase {
        name: "SettingsIcons"
        when: windowShown

        // Larger than any size the settings show an icon at.
        readonly property string icon: "data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' width='128' height='128'><rect width='128' height='128'/></svg>"

        function shows(page, name, size) {
            const image = findChild(page, name);
            verify(image !== null, name);
            tryCompare(image, "status", Image.Ready);
            tryCompare(image, "width", size);
            tryCompare(image, "height", size);
        }

        function test_a_large_plugin_icon_is_drawn_at_the_cards_size() {
            Shell.state = Object.assign({}, Shell.state, {
                mcPlugins: { environments: [{ id: "e", label: "Server", plugins: [
                    { environment: "e", id: "p", name: "A plugin", version: "1", description: "A plugin", status: "running", iconUrl: icon, settingsSchema: [], settingsPageUrl: "", screenshotUrls: [] }
                ] }] }
            });
            shows(createTemporaryObject(pluginsComponent, test), "mcPluginIcon", 32);
        }

        function test_a_large_agent_icon_is_drawn_at_the_rows_size() {
            Shell.state = Object.assign({}, Shell.state, {
                providerSettings: {
                    title: "Providers", description: "", status: "ready", health: null, environments: [], refreshing: false, checkedAt: "", environmentId: "e", providers: [],
                    wizard: { step: 0, steps: ["Driver"], saving: false, drivers: [], driver: "acp", driverLabel: "ACP", fields: [], instanceId: "", instanceIdError: "", label: "", accentColor: "", accountNote: "", registryBadge: "",
                        registry: { manual: false, busy: true, searching: false, selected: null, error: "", selectionError: "", query: "", agents: [
                            { id: "a", name: "Agent", version: "1", description: "An agent", website: "", iconUrl: icon, added: false }
                        ] } }
                }
            });
            shows(createTemporaryObject(providersComponent, test), "registryAgentIcon", 20);
        }
    }
}
