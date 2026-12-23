// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_PanelTabs.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

// The tabs of the side panel and of the stage: how large their close buttons
// are to press and to look at, and renaming one without a pointer.
Item {
    id: test

    readonly property var tabs: [
        { id: "diff", kind: "diff", title: "Diff", dock: "panel" },
        { id: "agents", kind: "agents", title: "Agents", dock: "panel" }
    ]

    // What the bricks asked for since the test began.
    property var requested: []

    width: 900
    height: 400

    Connections {
        target: Shell

        function onActionRequested(action, payload) {
            test.requested = test.requested.concat([{ action: action, payload: payload }]);
        }
    }

    PanelBodies {
        id: bodies
    }

    RightPanel {
        id: panel

        width: 440
        height: 400
        bodies: bodies
    }

    Stage {
        id: stage

        x: 450
        width: 440
        height: 400
        bodies: bodies
    }

    TestCase {
        name: "PanelTabs"
        when: windowShown

        function find(name) {
            return findChild(test, name);
        }

        function init() {
            test.requested = [];
            Shell.state = Object.assign({}, Shell.state, {
                panel: {
                    isOpen: true,
                    activeId: "",
                    width: 440,
                    tabs: test.tabs,
                    canAdd: { diff: true, files: true, agents: true, "pull-requests": true },
                    shownTabs: [],
                    stage: {
                        tabs: test.tabs,
                        panes: [],
                        layout: "single",
                        focusedPane: 0
                    }
                }
            });
            tryVerify(() => find("panelTab-diff") !== null && find("stageTab-diff") !== null);
            waitForRendering(panel);
        }

        function sent(action) {
            return test.requested.filter(each => each.action === action);
        }

        function test_a_tabs_close_button_is_large_enough_to_press_data() {
            return [
                { tag: "in the side panel", tab: "panelTab-diff", close: "panelClose-diff", padding: 16 },
                { tag: "on the stage", tab: "stageTab-diff", close: "stageTabClose-diff", padding: 16 }
            ];
        }

        // 24 to press and 20 drawn, where it was drawn before: the tab ends
        // half its padding after it.
        function test_a_tabs_close_button_is_large_enough_to_press(data) {
            const tab = find(data.tab);
            const close = find(data.close);
            verify(close.width >= 24 && close.height >= 24, "it is " + close.width + " by " + close.height + " to press");
            const drawn = close.background;
            compare(drawn.width, 20);
            compare(drawn.height, 20);
            fuzzyCompare(drawn.mapToItem(tab, 20, 0).x, tab.width - data.padding / 2, 0.01);
            fuzzyCompare(drawn.mapToItem(tab, 0, 10).y, tab.height / 2, 0.51);

            // The edge of the target, outside what is drawn.
            mouseClick(close, 1, close.height / 2);
            compare(sent("rightPanel.close").length, 1);
        }

        function test_f2_renames_the_tab_the_keyboard_is_on() {
            const tab = find("panelTab-diff");
            const field = find("panelRename-diff");
            tab.forceActiveFocus(Qt.TabFocusReason);
            keyClick(Qt.Key_F2);
            verify(field.visible, "the title is not being edited");
            verify(field.activeFocus);
            compare(field.selectedText, "Diff");
            field.text = "My changes";
            // Again in the field: what is typed stays.
            keyClick(Qt.Key_F2);
            compare(field.text, "My changes");
            keyClick(Qt.Key_Return);
            const renames = sent("rightPanel.rename");
            compare(renames.length, 1);
            compare(renames[0].payload.id, "diff");
            compare(renames[0].payload.title, "My changes");
            verify(!field.visible);
            verify(tab.activeFocus, "the keyboard left the tab");
        }

        function test_escape_gives_the_keyboard_back_to_the_tab() {
            const tab = find("panelTab-diff");
            tab.forceActiveFocus(Qt.TabFocusReason);
            keyClick(Qt.Key_F2);
            keyClick(Qt.Key_Escape);
            verify(!find("panelRename-diff").visible);
            compare(sent("rightPanel.rename").length, 0);
            verify(tab.activeFocus);
            // And the next name is kept.
            keyClick(Qt.Key_F2);
            find("panelRename-diff").text = "My changes";
            keyClick(Qt.Key_Return);
            compare(sent("rightPanel.rename").length, 1);
        }

        function test_a_double_click_on_the_title_still_renames() {
            const tab = find("panelTab-diff");
            const field = find("panelRename-diff");
            mouseDoubleClickSequence(tab, tab.width * 0.4, tab.height / 2);
            verify(field.visible);
            field.text = "My changes";
            keyClick(Qt.Key_Return);
            compare(sent("rightPanel.rename").length, 1);
        }
    }
}
