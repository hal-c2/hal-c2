// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_Composer.qml
import QtQuick
import QtQuick.Controls
import QtTest
import HalC2.Shell
import HalC2.Bricks

Item {
    id: test

    width: 900
    height: 400

    Composer {
        id: composer

        anchors.bottom: parent.bottom
        width: parent.width
    }

    TestCase {
        name: "Composer"
        when: windowShown

        function find(item, name) {
            if (item.objectName === name)
                return item;
            for (const child of item.children) {
                const found = find(child, name);
                if (found)
                    return found;
            }
            return null;
        }

        function showMachine(fields) {
            Shell.state = Object.assign({}, Shell.state, {
                workspace: Object.assign({
                    environmentShown: true,
                    environmentChangeable: false,
                    environments: [{ label: "server", current: true, environmentId: "server", key: "server" }],
                    branch: null,
                    branchChangeable: false,
                    branchSwitchPending: false,
                    branches: [],
                    branchesTotal: 0,
                    envMode: "local",
                    envModeChangeable: false,
                    envModeLabel: "Local",
                    isDraft: false
                }, fields)
            });
        }

        function cleanup() {
            mouseMove(test, 1, 1);
            Shell.state = Object.assign({}, Shell.state, { workspace: null });
        }

        function test_a_locked_machine_says_why_data() {
            return [
                { tag: "started thread", isDraft: false, why: "Chosen when a thread starts." },
                { tag: "new thread", isDraft: true, why: "The project is on no other machine." }
            ];
        }
        // The picker is disabled then, and gets no hover of its own.
        function test_a_locked_machine_says_why(data) {
            showMachine({ isDraft: data.isDraft });
            const picker = find(composer, "hostPicker");
            tryVerify(() => picker.visible && picker.width > 0);
            compare(picker.enabled, false);
            mouseMove(picker, picker.width / 2, picker.height / 2);
            tryVerify(() => picker.parent.ToolTip.visible);
            compare(picker.parent.ToolTip.text, data.why);
            compare(picker.Accessible.description, data.why);
        }

        function test_a_machine_to_choose_has_nothing_to_explain() {
            showMachine({ environmentChangeable: true, isDraft: true });
            const picker = find(composer, "hostPicker");
            tryVerify(() => picker.visible && picker.width > 0);
            mouseMove(picker, picker.width / 2, picker.height / 2);
            tryVerify(() => picker.hovered);
            compare(picker.parent.ToolTip.visible, false);
        }
    }
}
