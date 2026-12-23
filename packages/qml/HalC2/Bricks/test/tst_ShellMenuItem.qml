// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_ShellMenuItem.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

Item {
    id: test

    width: 600
    height: 100

    ShellMenuItem {
        id: item

        width: 600
        text: "Upstream"
    }

    // The same characters in the same font, as they stand.
    Text {
        id: literal

        font: item.font
        text: item.detail
        textFormat: Text.PlainText
    }

    TestCase {
        name: "ShellMenuItem"
        when: windowShown

        // Git allows "<" and ">" in a branch name: it is a name, not markup.
        function test_a_detail_that_reads_as_markup_is_drawn_as_it_is() {
            item.detail = "<b>main</b>";
            const drawn = findChild(item, "menuItemDetail");
            verify(drawn.visible);
            compare(drawn.implicitWidth, literal.implicitWidth);
            compare(item.Accessible.description, "<b>main</b>");
        }
    }
}
