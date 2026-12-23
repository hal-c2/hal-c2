// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_TitleBar.qml
import QtQuick
import QtQuick.Window
import QtTest
import HalC2.Bricks

Item {
    id: test

    width: 800
    height: 100

    Window {
        id: titled

        title: "Fix the sidebar"
    }

    TitleBar {
        id: bar

        width: 800
        window: titled
        status: Item {
            id: counts

            implicitWidth: 0
            implicitHeight: 10
        }
    }

    TestCase {
        name: "TitleBar"
        when: windowShown

        function middle(item) {
            return item.mapToItem(bar, item.width / 2, 0).x;
        }

        function init() {
            counts.implicitWidth = 0;
            titled.title = "Fix the sidebar";
            waitForRendering(bar);
        }

        function test_the_title_stays_in_the_middle_as_the_status_changes() {
            const title = findChild(bar, "titleBarTitle");
            fuzzyCompare(middle(title), 400, 1);
            counts.implicitWidth = 180;
            tryVerify(() => counts.width === 180);
            fuzzyCompare(middle(title), 400, 1);
        }

        function test_a_long_title_gives_way_to_the_status() {
            const title = findChild(bar, "titleBarTitle");
            counts.implicitWidth = 180;
            titled.title = "Keep the sidebar's rows aligned ".repeat(8);
            tryVerify(() => counts.width === 180 && title.truncated);
            verify(title.mapToItem(bar, title.width, 0).x <= counts.mapToItem(bar, 0, 0).x);
            verify(title.mapToItem(bar, 0, 0).x >= 0);
        }
    }
}
