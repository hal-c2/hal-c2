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
    height: 700

    Component {
        id: sidebarComponent

        Sidebar {
            width: 256
        }
    }

    function sidebarState(open) {
        const threads = [];
        for (let i = 0; i < 40; i++) {
            threads.push({
                key: "t" + i,
                threadId: "t" + i,
                title: "Thread " + i,
                branch: "main",
                projectKey: "p",
                state: "",
                updatedAt: "2026-01-16T17:00:00Z"
            });
        }
        return {
            mode: "inbox",
            projects: [],
            scopeProjectKey: null,
            drafts: [],
            pinned: [],
            active: threads,
            working: [],
            snoozed: [],
            settled: [],
            settledTotal: 0,
            selectedKeys: [],
            activeThreadKey: open,
            activeDraftId: null
        };
    }

    TestCase {
        name: "Sidebar"
        when: windowShown

        function cleanup() {
            Theme.fontScale = 1;
            Shell.state = Object.assign({}, Shell.state, {
                sidebar: null
            });
        }

        function test_the_open_thread_is_in_view_once_the_list_has_a_height_data() {
            return [
                { tag: "a thread below the first screen", open: 30 },
                { tag: "a thread at the first screen's end", open: 11 },
                { tag: "the first thread", open: 0 }
            ];
        }

        // The app starts on a thread before the window has laid the list out:
        // the row came up half hidden under the list's top edge.
        function test_the_open_thread_is_in_view_once_the_list_has_a_height(data) {
            Shell.state = Object.assign({}, Shell.state, {
                sidebar: test.sidebarState("t" + data.open)
            });
            const sidebar = createTemporaryObject(sidebarComponent, test, {
                height: 0
            });
            const list = findChild(sidebar, "list");
            wait(50);
            compare(list.height, 0);

            sidebar.height = 700;
            tryVerify(() => list.height > 0);
            wait(50);

            const row = list.itemAtIndex(data.open);
            verify(row !== null, "the open thread has no row in the list");
            verify(row.y >= list.contentY - 0.5, "the row is cut at the top");
            verify(row.y + row.height <= list.contentY + list.height + 0.5, "the row is cut at the bottom");
        }

        // Rows that come in above it, or a scroll, leave the open thread out of
        // view: Tab into the list put the cursor there, and showed nothing.
        function test_the_cursor_is_in_view_when_the_keyboard_comes_to_the_list() {
            Shell.state = Object.assign({}, Shell.state, {
                sidebar: test.sidebarState("t30")
            });
            const sidebar = createTemporaryObject(sidebarComponent, test, {
                height: 700
            });
            const list = findChild(sidebar, "list");
            tryVerify(() => list.contentY > 0);
            wait(50);
            list.positionViewAtBeginning();
            verify(list.itemAtIndex(30) === null, "the open thread is still in view");

            list.forceActiveFocus(Qt.TabFocusReason);

            compare(list.cursorKey, sidebar.rows[30].rowKey);
            tryVerify(() => list.itemAtIndex(30) !== null);
            const row = list.itemAtIndex(30);
            verify(row.focused, "the row does not show the cursor");
            verify(row.y >= list.contentY - 0.5, "the row is cut at the top");
            verify(row.y + row.height <= list.contentY + list.height + 0.5, "the row is cut at the bottom");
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
                    width: 0
                }
            ];
        }

        function test_every_button_is_in_the_sidebar(data) {
            Theme.fontScale = data.scale;
            const sidebar = createTemporaryObject(sidebarComponent, test, {
                height: 700,
                model: Object.assign(test.sidebarState(null), {
                    mode: "list",
                    active: []
                })
            });
            sidebar.width = data.width || sidebar.minimumWidth;
            for (const name of ["newThread", "sidebarMenuButton", "addProject", "footerSettingsButton", "footerPullRequestsButton", "footerUsageButton", "spaceButton", "flowsButton"]) {
                const button = findChild(sidebar, name);
                verify(button !== null, name);
                tryVerify(() => button.mapToItem(sidebar, button.width, 0).x <= sidebar.width, 1000, name + " ends inside");
            }
        }
    }
}
