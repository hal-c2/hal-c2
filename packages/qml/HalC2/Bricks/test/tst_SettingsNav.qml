// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_SettingsNav.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

Item {
    id: test

    width: 256
    height: 2400

    SettingsNav {
        id: nav

        width: 256
        height: parent.height
    }

    TestCase {
        name: "SettingsNav"
        when: windowShown

        function cleanup() {
            Theme.fontScale = 1;
            nav.systemTextScale = 1;
            nav.touchRows = false;
        }

        // Where `item` is in the list: its left, top, right and bottom.
        function box(item) {
            const at = item.mapToItem(nav, 0, 0);
            return { left: at.x, top: at.y, right: at.x + item.width, bottom: at.y + item.height };
        }

        // Every section's row, with its icon and its label.
        function rows() {
            const found = [];
            for (let i = 0; i < nav.rows.length; ++i) {
                const row = findChild(nav, "settingsRow" + i);
                verify(row !== null, `row ${i} is there`);
                found.push({
                    name: nav.rows[i].label,
                    row: row,
                    icon: findChild(row, "settingsRowIcon"),
                    title: findChild(row, "settingsRowTitle")
                });
            }
            verify(found.length > 3);
            return found;
        }

        function test_the_icons_grow_with_their_labels_data() {
            return [
                { tag: "the normal size", scale: 1, system: 1, icon: 16 },
                { tag: "the smallest interface font", scale: 0.75, system: 1, icon: 16 },
                { tag: "the largest interface font", scale: 1.25, system: 1, icon: 20 },
                { tag: "the system's text a third larger", scale: 1, system: 1.3, icon: 21 },
                { tag: "the system's text twice as large", scale: 1, system: 2, icon: 32 },
                { tag: "both at their largest", scale: 1.25, system: 2, icon: 32 },
                { tag: "a phone, the system's text twice as large", scale: 1, system: 2, icon: 32, touch: true }
            ];
        }

        // #3912: they stayed at 16px beside labels twice as large.
        function test_the_icons_grow_with_their_labels(data) {
            Theme.fontScale = data.scale;
            nav.systemTextScale = data.system;
            nav.touchRows = data.touch === true;
            wait(0);
            const all = rows();
            const first = box(all[0].icon).left;
            for (const { name, row, icon, title } of all) {
                compare(icon.width, data.icon, name);
                compare(icon.height, data.icon, name);
                const mark = box(icon), text = box(title), edge = box(row);
                compare(mark.left, first, `${name}: the icons share a column`);
                compare(text.left, first + data.icon + Theme.space.sm, `${name}: the labels start together`);
                compare(mark.top, Math.round(mark.top), `${name}: on whole pixels`);
                verify(mark.top >= edge.top && mark.bottom <= edge.bottom, `${name}: the icon inside its row`);
                verify(text.right <= edge.right - row.rightPadding, `${name}: the label inside the list`);
            }
        }

        function test_the_normal_size_keeps_its_row_height() {
            for (const { name, row } of rows())
                compare(row.height, 28, name);
        }
    }
}
