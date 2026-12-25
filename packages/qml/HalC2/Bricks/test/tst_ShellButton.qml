// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_ShellButton.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

Item {
    id: test

    property string word: ""

    width: 300
    height: 200

    ShellButton {
        id: icon

        iconName: "info"
    }

    ShellButton {
        id: shownButton

        iconName: "info"
        text: test.word
    }

    ShellButton {
        id: hiddenButton

        visible: false
        iconName: "info"
        text: test.word
    }

    TestCase {
        name: "ShellButton"
        when: windowShown

        function cleanup() {
            Theme.fontScale = 1;
            test.word = "";
        }

        function test_an_icon_alone_keeps_its_height_at_any_text_size_data() {
            return [
                { tag: "the normal size", scale: 1 },
                { tag: "twice the size", scale: 2 },
                { tag: "three times the size", scale: 3 }
            ];
        }

        function test_an_icon_alone_keeps_its_height_at_any_text_size(data) {
            Theme.fontScale = data.scale;
            tryCompare(findChild(icon, "contents"), "implicitHeight", icon.iconSize);
        }

        // ShellSplitButton measures its label on a button that is never shown.
        function test_a_hidden_button_is_as_wide_as_a_shown_one_when_its_words_arrive() {
            const bare = hiddenButton.implicitWidth;
            test.word = "Commit";
            tryVerify(() => shownButton.implicitWidth > bare);
            tryCompare(hiddenButton, "implicitWidth", shownButton.implicitWidth);
        }
    }
}
