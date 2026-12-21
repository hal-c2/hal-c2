// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_ShellTabs.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

Item {
    id: test

    width: 400
    height: 100

    ShellTabs {
        id: strip

        touch: true
        windowControls: false
        width: 400
    }

    TestCase {
        name: "ShellTabs"
        when: windowShown

        function tabNamed(key) {
            return findChild(strip, "tab:" + key);
        }

        function scrollerOf(tab) {
            let item = tab.parent;
            while (item && item.contentX === undefined)
                item = item.parent;
            return item;
        }

        function cleanup() {
            strip.width = 400;
            Shell.state = Object.assign({}, Shell.state, {
                mcPlugins: { pages: [] },
                route: null
            });
        }

        // Narrowing the strip keeps its scroll, so the chosen tab is
        // revealed again rather than left cut off at the edge.
        function test_the_chosen_tab_stays_in_view_when_the_strip_narrows() {
            const pages = [];
            for (let i = 0; i < 8; i++)
                pages.push({ key: "page" + i, title: "Plugin page " + i, icon: "box" });
            Shell.state = Object.assign({}, Shell.state, {
                mcPlugins: { pages: pages }
            });
            tryVerify(() => tabNamed("page7") !== null);
            const tab = tabNamed("page4");
            const scroller = scrollerOf(tab);
            Shell.state = Object.assign({}, Shell.state, {
                route: { kind: "home", tab: "page4" }
            });
            tryVerify(() => tab.active);
            tryVerify(() => tab.x + tab.width <= scroller.contentX + scroller.width + 0.5);

            strip.width = 220;
            tryVerify(() => tab.x + tab.width <= scroller.contentX + scroller.width + 0.5, 1000, "the chosen tab ends past the strip's right edge");
            verify(tab.x >= scroller.contentX - 0.5);
        }
    }
}
