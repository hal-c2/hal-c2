// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     plugins/theme-editor/test/tst_ThemeEditorOverlay.qml
import HalC2.Shell
import Ljos.Components as L
import QtQuick
import QtTest
import "../ui"

// A TestCase is never visible, so what it clicks lives beside it.
Item {
    id: test

    width: 640
    height: 480

    // The app the picker reads, under the overlay: a rectangle of a .ljos
    // brick, whose colour is its `fill`, then one and a text of plain QML.
    L.Card {
        id: card

        width: 100
        height: 100
    }

    Rectangle {
        x: 200
        width: 100
        height: 100
        color: "#00ff00"
    }

    Text {
        x: 400
        width: 100
        height: 100
        color: "#0000ff"
        text: "HAL-C2"
    }

    ThemeEditorOverlay {
        anchors.fill: parent
    }

    TestCase {
        name: "ThemeEditorOverlay"
        when: windowShown

        function pick(x, y) {
            Themes.picked = {};
            Themes.inspecting = true;
            mouseClick(test, x, y);
            compare(Themes.inspecting, false, "the click picked");
            return Themes.picked.color;
        }

        function cleanup() {
            Themes.inspecting = false;
            Themes.clear();
        }

        function test_a_ljos_rectangle_is_picked_by_its_fill() {
            verify(card.fill.a > 0, "the card paints");
            compare(pick(50, 98), card.fill.toString());
        }

        function test_plain_items_are_picked_by_their_color() {
            compare(pick(250, 50), "#00ff00");
            compare(pick(450, 50), "#0000ff");
        }

        function test_nothing_painted_picks_nothing() {
            compare(pick(350, 300), "");
        }
    }
}
