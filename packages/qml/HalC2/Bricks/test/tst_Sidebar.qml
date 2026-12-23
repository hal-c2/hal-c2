// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_Sidebar.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

Item {
    id: test

    width: 256
    height: 600

    Sidebar {
        id: sidebar

        anchors.fill: parent
        model: ({
                mode: "list",
                scopeProjectKey: null,
                projects: [],
                drafts: [],
                pinned: [],
                active: [],
                working: [],
                snoozed: [],
                settled: [],
                settledTotal: 0
            })
    }

    TestCase {
        name: "Sidebar"
        when: windowShown

        function cleanup() {
            Theme.fontScale = 1;
            test.width = 256;
        }

        function test_every_button_is_in_the_sidebar_data() {
            return [
                {
                    tag: "default",
                    scale: 1,
                    width: 256
                },
                {
                    tag: "double text",
                    scale: 2,
                    width: 256
                },
                {
                    tag: "double text, narrowest",
                    scale: 2,
                    width: sidebar.minimumWidth
                }
            ];
        }

        function test_every_button_is_in_the_sidebar(data) {
            Theme.fontScale = data.scale;
            test.width = data.width;
            for (const name of ["newThread", "sidebarMenuButton", "addProject", "footerSettingsButton", "footerPullRequestsButton", "footerUsageButton", "spaceButton", "flowsButton"]) {
                const button = findChild(sidebar, name);
                verify(button !== null, name);
                tryVerify(() => button.mapToItem(sidebar, button.width, 0).x <= sidebar.width, 1000, name + " ends inside");
            }
        }
    }
}
