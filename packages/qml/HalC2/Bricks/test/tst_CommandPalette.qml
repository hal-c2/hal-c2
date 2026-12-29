// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_CommandPalette.qml
import QtQuick
import QtQuick.Controls.Basic
import QtTest
import HalC2.Shell
import HalC2.Bricks

// What the palette's rows say, and that they stay where they are.
Item {
    id: test

    width: 700
    height: 500

    // The tests' own PaletteModel, whose rows a test appends.
    readonly property var model: PaletteModel

    CommandPalette {
        id: palette
    }

    TestCase {
        name: "CommandPalette"
        when: windowShown

        function row(title, extra) {
            return Object.assign({ title: title, description: "", reason: "", group: "Threads", shortcut: "", kind: "thread", runnable: true, current: false }, extra ?? {});
        }

        // Every item under `item` that `matches`.
        function all(item, matches, found) {
            found = found ?? [];
            if (matches(item))
                found.push(item);
            for (const child of item.children ?? [])
                all(child, matches, found);
            return found;
        }

        // The texts of the palette that are shown, by what they say.
        function textSaying(said) {
            return all(palette.contentItem, item => item.textFormat !== undefined && item.visible && item.text === said)[0] ?? null;
        }

        function top(said) {
            const text = textSaying(said);
            verify(text !== null, `"${said}" is shown`);
            return text.mapToItem(test, 0, 0).y;
        }

        function show(rows) {
            for (const each of rows)
                test.model.append(each);
            test.model.open = true;
            tryCompare(palette, "opened", true);
            tryVerify(() => textSaying(rows[rows.length - 1].title) !== null);
        }

        function cleanup() {
            test.model.open = false;
            tryCompare(palette, "visible", false);
            test.model.clear();
            test.model.status = "";
            test.model.highlighted = 0;
        }

        function test_a_row_says_why_it_is_listed() {
            show([row("Tidy", { description: "shop", reason: "Branch: zebra" }), row("Zebra")]);
            verify(textSaying("Branch: zebra") !== null);
            const reasons = all(palette.contentItem, item => item.objectName === "commandPaletteReason" && item.visible);
            compare(reasons.length, 1);
            const rows = all(palette.contentItem, item => item.runnable === true);
            compare(rows[0].Accessible.name, "Tidy, shop, Branch: zebra");
        }

        // Titles, branches and what was said are anyone's to write.
        function test_what_a_row_says_is_never_markup() {
            const markup = "<img src='http://example.invalid/x.png'><b>bold</b>";
            show([row(markup, { description: markup + "d", reason: markup + "r" })]);
            for (const said of [markup, markup + "d", markup + "r"])
                compare(textSaying(said).textFormat, Text.PlainText, said);
        }

        // An environment going away, and coming back, says so under the list.
        function test_an_unreachable_environment_moves_no_row() {
            show([row("One"), row("Two"), row("Three")]);
            const before = [top("One"), top("Two"), top("Three")];
            const height = palette.height;
            test.model.status = "Not searched (offline): Desk";
            tryVerify(() => palette.height > height);
            verify(top("Not searched (offline): Desk") > top("Three"));
            compare([top("One"), top("Two"), top("Three")], before);
            test.model.status = "";
            tryCompare(palette, "height", height);
            compare([top("One"), top("Two"), top("Three")], before);
        }

        // With more rows than fit, the footer is on the palette, under a
        // whole row.
        function test_the_footer_fits_under_a_full_list() {
            const rows = [];
            for (let i = 0; i < 40; ++i)
                rows.push(row(`Thread ${i}`));
            for (const each of rows)
                test.model.append(each);
            test.model.status = "Not searched (offline): Desk";
            test.model.open = true;
            tryCompare(palette, "opened", true);
            tryVerify(() => textSaying("Not searched (offline): Desk") !== null);
            const footer = textSaying("Not searched (offline): Desk");
            const list = all(palette.contentItem, item => item.objectName === "commandPaletteList")[0];
            // The palette is laid out again once its rows are placed: both
            // hold at once only when that is done.
            const footerInside = () => footer.mapToItem(test, 0, footer.height).y <= palette.y + palette.height;
            const endsOnAWholeRow = () => {
                let end = 0;
                for (let i = 0; i < list.count; ++i) {
                    const each = list.itemAtIndex(i);
                    if (each && each.y + each.height - list.originY <= list.height + 0.5)
                        end = each.y + each.height - list.originY;
                }
                return end > 0 && Math.abs(end - list.height) <= 1;
            };
            tryVerify(() => footerInside() && endsOnAWholeRow());
        }
    }
}
