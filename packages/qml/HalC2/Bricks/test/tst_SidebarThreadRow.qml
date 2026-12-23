// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_SidebarThreadRow.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

Item {
    id: test

    width: 400
    height: 200

    SidebarThreadRow {
        id: row

        readonly property double now: Date.parse("2026-12-22T17:00:00Z")

        width: 256
        height: implicitHeight
        active: false
        projectName: "hal-c2"
        item: test.thread("", "2026-01-16T17:00:00Z")
    }

    function thread(state, at) {
        return {
            threadId: "t",
            title: "Keep the terminal's scrollback when it reopens",
            branch: "main",
            state: state,
            updatedAt: at
        };
    }

    TestCase {
        name: "SidebarThreadRow"
        when: windowShown

        function init() {
            row.slim = false;
            row.item = test.thread("", "2026-01-16T17:00:00Z");
            row.ageNow = row.now;
        }

        function cleanup() {
            Theme.fontScale = 1;
        }

        function sizes() {
            return [
                { tag: "a card at the normal size", scale: 1, slim: false },
                { tag: "a card at twice the size", scale: 2, slim: false },
                { tag: "a slim row at the normal size", scale: 1, slim: true },
                { tag: "a slim row at twice the size", scale: 2, slim: true }
            ];
        }

        function test_the_age_keeps_clear_of_the_title_data() {
            return sizes();
        }

        // #3715: at large text the age covered the end of the title.
        function test_the_age_keeps_clear_of_the_title(data) {
            Theme.fontScale = data.scale;
            row.slim = data.slim;
            wait(0);
            const title = findChild(row, "cardTitle");
            const age = findChild(row, "rowAge");
            compare(age.text, "11mo");
            verify(title.truncated);
            const end = title.mapToItem(row, title.width, title.baselineOffset);
            const start = age.mapToItem(row, 0, age.baselineOffset);
            verify(start.x - end.x >= Theme.space.sm, `${start.x - end.x}px between them`);
            fuzzyCompare(start.y, end.y, 0.5);
            verify(row.height >= title.height);
        }

        function test_a_change_of_state_moves_nothing_data() {
            return sizes();
        }

        function test_a_change_of_state_moves_nothing(data) {
            Theme.fontScale = data.scale;
            row.slim = data.slim;
            wait(0);
            const title = findChild(row, "cardTitle");
            const width = title.width;
            const height = row.height;
            for (const state of ["working", "approval", "woke", ""]) {
                row.item = test.thread(state, "2026-01-16T17:00:00Z");
                wait(0);
                compare(title.width, width, state);
                compare(row.height, height, state);
            }
        }

        // The mark on the left, the title and the state share a line.
        function test_the_state_sits_on_the_titles_line() {
            row.item = test.thread("approval", "2026-01-16T17:00:00Z");
            wait(0);
            const title = findChild(row, "cardTitle");
            const icon = findChild(row, "statusIcon");
            verify(icon.visible);
            const middle = title.mapToItem(row, 0, title.height / 2).y;
            fuzzyCompare(icon.mapToItem(row, 0, icon.height / 2).y, middle, 1);
        }
    }
}
