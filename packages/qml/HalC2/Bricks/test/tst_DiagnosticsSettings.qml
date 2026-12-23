// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_DiagnosticsSettings.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

Item {
    id: test

    width: 700
    height: 900

    DiagnosticsSettings {
        id: page

        anchors.fill: parent
    }

    TestCase {
        name: "DiagnosticsSettings"
        when: windowShown

        function diagnosed(logs, windows) {
            Shell.state = Object.assign({}, Shell.state, {
                diagnostics: {
                    processes: {},
                    history: { windows: windows },
                    traces: {},
                    logs: { available: logs }
                }
            });
        }

        function cleanup() {
            diagnosed(false, []);
        }

        // Review of hal-c2#3866: a heading that had no controls when the page
        // opened shows the ones that turn up later.
        function test_the_logs_button_shows_once_the_environment_says_it_has_logs() {
            diagnosed(false, []);
            const button = findChild(page, "openLogs");
            verify(button !== null);
            compare(button.visible, false);
            diagnosed(true, []);
            tryCompare(button, "visible", true);
            tryVerify(() => button.width > 0 && button.parent.width >= button.width);
        }
    }
}
