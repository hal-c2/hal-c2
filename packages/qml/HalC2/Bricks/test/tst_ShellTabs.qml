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

        function showPages(count) {
            const pages = [];
            for (let i = 0; i < count; i++)
                pages.push({ key: "page" + i, title: "Plugin page " + i, icon: "box" });
            Shell.state = Object.assign({}, Shell.state, {
                mcPlugins: { pages: pages }
            });
            const last = "page" + (count - 1);
            tryVerify(() => tabNamed(last) !== null);
            return scrollerOf(tabNamed(last));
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
            const scroller = showPages(8);
            const tab = tabNamed("page4");
            Shell.state = Object.assign({}, Shell.state, {
                route: { kind: "home", tab: "page4" }
            });
            tryVerify(() => tab.active);
            tryVerify(() => tab.x + tab.width <= scroller.contentX + scroller.width + 0.5);

            strip.width = 220;
            tryVerify(() => tab.x + tab.width <= scroller.contentX + scroller.width + 0.5, 1000, "the chosen tab ends past the strip's right edge");
            verify(tab.x >= scroller.contentX - 0.5);
        }

        function test_an_end_fades_only_while_tabs_go_on_past_it() {
            const left = findChild(strip, "tabsGoOnLeft");
            const right = findChild(strip, "tabsGoOnRight");
            const scroller = showPages(1);
            tryVerify(() => scroller.contentWidth <= scroller.width);
            verify(!left.visible && !right.visible, "tabs that all fit fade at an end");

            showPages(8);
            tryVerify(() => right.visible);
            verify(!left.visible);
            scroller.contentX = 100;
            verify(left.visible && right.visible);
            scroller.contentX = scroller.contentWidth - scroller.width;
            tryVerify(() => !right.visible);
            verify(left.visible);
        }

        function test_a_mouse_wheel_reaches_the_last_tab() {
            const scroller = showPages(8);
            scroller.contentX = 0;
            tryVerify(() => scroller.contentWidth > scroller.width);
            for (let i = 0; i < 30; i++)
                mouseWheel(strip, 200, strip.height / 2, 0, -120);
            tryCompare(scroller, "contentX", scroller.contentWidth - scroller.width);
        }

        function test_a_tab_the_keyboard_reaches_comes_into_view() {
            const scroller = showPages(8);
            scroller.contentX = 0;
            const tab = tabNamed("page6");
            verify(tab.x > scroller.width);
            tab.forceActiveFocus(Qt.TabFocusReason);
            tryVerify(() => tab.x >= scroller.contentX && tab.x + tab.width <= scroller.contentX + scroller.width);
        }

        // The ring shows where the tab ends up, not where it was: apps/mobile/audit/allow
        // lets the design audit through on this, which looks where the tab was.
        function test_a_tab_the_keyboard_reaches_draws_a_ring() {
            const scroller = showPages(8);
            scroller.contentX = 0;
            for (let i = 0; i < 8; i++) {
                const tab = tabNamed("page" + i);
                tab.forceActiveFocus(Qt.TabFocusReason);
                wait(0);
                const at = tab.mapToItem(strip, 0, 0);
                const picture = grabImage(strip);
                const x = Math.round(at.x + tab.width / 2);
                verify(x > 0 && x < strip.width, "page" + i + " is out of view");
                verify(Qt.colorEqual(picture.pixel(x, Math.round(at.y)), Theme.palette.color("focus", "#3b82f6")), "page" + i + " has no ring: " + picture.pixel(x, Math.round(at.y)));
            }
        }
    }
}
