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

        // A row of the default 256px list, which keeps 8px on each side.
        width: 240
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

    // The same thread as a plugin's, with that plugin's mark on its row.
    function marked(mark, state) {
        return Object.assign(test.thread(state, "2026-12-22T15:00:00Z"), {
            environmentId: "e",
            canSettle: true,
            canSnooze: true,
            plugin: { id: "code-review", kind: "review", says: mark }
        });
    }

    TestCase {
        name: "SidebarThreadRow"
        when: windowShown

        function init() {
            row.slim = false;
            row.focused = false;
            row.width = 240;
            row.systemTextScale = 1;
            row.item = test.thread("", "2026-01-16T17:00:00Z");
            row.ageNow = row.now;
        }

        function initTestCase() {
            Shell.state = Object.assign({}, Shell.state, {
                mcPlugins: {
                    threadKinds: {
                        "e/code-review/review": { rowMark: Qt.resolvedUrl("RowMarkFixture.qml").toString() }
                    }
                }
            });
        }

        function cleanup() {
            Theme.fontScale = 1;
        }

        // Where `item` is in the row: its left, top, right and bottom.
        function box(item) {
            const at = item.mapToItem(row, 0, 0);
            return { left: at.x, top: at.y, right: at.x + item.width, bottom: at.y + item.height };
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

        function test_large_text_leaves_the_title_its_room_beside_a_plugins_mark_data() {
            return [
                { tag: "a card", slim: false, mark: "Approve", width: 240 },
                { tag: "a card with a long mark", slim: false, mark: "Approve · sandbox", width: 240, cut: true },
                { tag: "a slim row", slim: true, mark: "Approve", width: 240 },
                { tag: "a slim row with a long mark", slim: true, mark: "Approve · sandbox", width: 240, cut: true },
                { tag: "a card in the narrowest list", slim: false, mark: "Approve", width: 192 }
            ];
        }

        // #3912: the mark grew with the text and the list did not, so three
        // letters of the title were left.
        function test_large_text_leaves_the_title_its_room_beside_a_plugins_mark(data) {
            Theme.fontScale = 2;
            row.slim = data.slim;
            row.width = data.width;
            row.item = test.thread("", "2026-12-22T15:00:00Z");
            wait(0);
            const title = findChild(row, "cardTitle");
            const unmarked = title.width;
            row.item = test.marked(data.mark, "");
            wait(0);
            const mark = findChild(row, "rowMarkFixture");
            verify(mark !== null && mark.visible);
            compare(title.width, unmarked, "the mark takes nothing from the title");
            verify(title.width >= 4 * Theme.type.body.size, `${title.width}px for the title`);
            const place = box(mark);
            verify(place.top >= box(title).bottom, "under the title");
            verify(place.right <= box(title).right, "inside the line");
            verify(place.bottom <= row.height, "inside the row");
            const label = findChild(mark, "badgeLabel");
            verify(box(label).left >= place.left && box(label).right <= place.right, "its text inside the mark");
            compare(label.truncated, data.cut === true, "cut short only without room for it");
        }

        // The largest text the interface font can be set to, and text the
        // system asks to be larger, which the theme's sizes do not say.
        function test_larger_text_moves_a_plugins_mark_under_the_title_data() {
            return [
                { tag: "the largest interface font", scale: 1.25, system: 1 },
                { tag: "the system's text a fifth larger", scale: 1, system: 1.2 },
                { tag: "the system's text twice as large", scale: 1, system: 2 }
            ];
        }

        function test_larger_text_moves_a_plugins_mark_under_the_title(data) {
            row.item = test.marked("Approve", "");
            wait(0);
            const title = findChild(row, "cardTitle");
            verify(box(findChild(row, "rowMarkFixture")).left > box(title).right, "beside it at the normal size");
            Theme.fontScale = data.scale;
            row.systemTextScale = data.system;
            wait(0);
            verify(box(findChild(row, "rowMarkFixture")).top >= box(title).bottom, "under the title");
        }

        function test_a_marked_row_keeps_still_data() {
            return sizes();
        }

        // Its height and its mark, while the thread changes state, the plugin
        // changes the mark's words and the actions come and go.
        function test_a_marked_row_keeps_still(data) {
            Theme.fontScale = data.scale;
            row.slim = data.slim;
            row.item = test.marked("Approve", "");
            wait(0);
            const height = row.height;
            const top = box(findChild(row, "rowMarkFixture")).top;
            const title = findChild(row, "cardTitle");
            const below = top >= box(title).bottom;
            const words = ["Queued", "Reviewing", "Approve · sandbox"];
            for (const state of ["working", "approval", "input", "failed", "done", "woke", ""]) {
                for (const focused of [false, true]) {
                    row.focused = focused;
                    row.item = Object.assign(test.marked("", state), { plugin: undefined });
                    wait(0);
                    const unmarked = title.width;
                    for (const mark of words) {
                        row.item = test.marked(mark, state);
                        wait(0);
                        const says = `${state} ${mark}`;
                        compare(row.height, height, says);
                        compare(box(findChild(row, "rowMarkFixture")).top, top, says);
                        if (below) {
                            compare(title.width, unmarked, says);
                        }
                    }
                }
            }
        }

        function test_the_normal_size_keeps_a_plugins_mark_beside_the_lines_data() {
            return [
                { tag: "a card", slim: false, height: 52 },
                { tag: "a slim row", slim: true, height: 28 }
            ];
        }

        function test_the_normal_size_keeps_a_plugins_mark_beside_the_lines(data) {
            row.slim = data.slim;
            row.item = test.marked("Approve", "");
            wait(0);
            compare(row.height, data.height);
            const title = box(findChild(row, "cardTitle"));
            const place = box(findChild(row, "rowMarkFixture"));
            const slot = box(findChild(row, "statusSlot"));
            compare(place.left - title.right, Theme.space.sm);
            compare(slot.left - place.right, Theme.space.sm);
            fuzzyCompare((place.top + place.bottom) / 2, row.height / 2, 1);
            compare(findChild(row, "rowDetailProject").visible, !data.slim);
        }
    }
}
