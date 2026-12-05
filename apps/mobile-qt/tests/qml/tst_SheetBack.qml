import QtQuick
import QtTest
import "../../qml/HalC2/Mobile"
import HalC2.Shell

// Android's back on the phone's sheet and dialog: a popup closes itself on
// Escape only, and the shell's back is blocked while a modal one is open.
Item {
    id: root

    width: 400
    height: 700

    SpaceSheet {
        id: sheet
    }

    SpaceTextDialog {
        id: dialog

        parent: root
    }

    TestCase {
        name: "SheetBack"
        when: windowShown

        function test_back_closes_a_sheet_that_asked_twice() {
            let chosen = 0;
            sheet.ask([{ id: "a", label: "A" }], () => sheet.ask([{ id: "", label: "Nothing", enabled: false }], () => ++chosen));
            tryCompare(sheet, "opened", true);
            sheet.choose("a");
            tryCompare(sheet, "opened", true);
            keyClick(Qt.Key_Back);
            tryCompare(sheet, "visible", false);
            compare(chosen, 0);
        }

        function test_back_cancels_the_text_dialog() {
            let answers = 0;
            dialog.ask({ title: "Name", action: "Save" }, () => ++answers);
            tryCompare(dialog, "opened", true);
            keyClick(Qt.Key_Back);
            tryCompare(dialog, "visible", false);
            compare(answers, 0);
        }
    }
}
