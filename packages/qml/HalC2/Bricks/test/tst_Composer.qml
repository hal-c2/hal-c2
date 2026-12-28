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

    // The one-control picker on its own, for what its button says after the model.
    Component {
        id: pickerComponent

        ModelPicker {
            docked: true
        }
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

        function test_the_model_button_caps_what_follows_the_model_data() {
            return [
                { tag: "short", says: "High", capped: false },
                { tag: "long", says: "Extended thinking with a very long name", capped: true }
            ];
        }
        // The effort and the context window take their own width up to a cap,
        // then elide, and the model's name keeps exactly its own.
        function test_the_model_button_caps_what_follows_the_model(data) {
            const select = fields => Object.assign({ type: "select", label: "Option", value: "x", choices: [{ id: "x", label: data.says }] }, fields);
            const picker = createTemporaryObject(pickerComponent, test, {
                options: [select({ id: "effort", effort: true }), select({ id: "contextWindow" })]
            });
            for (const name of ["modelPickerEffort", "modelPickerContextWindow"]) {
                const label = findChild(picker, name);
                // The layout rounds a width up to whole pixels.
                tryVerify(() => Math.abs(label.width - (data.capped ? Theme.control.md * 3 : label.implicitWidth)) < 1);
                compare(label.truncated, data.capped, name);
            }
            const title = findChild(picker, "modelPickerTitle");
            fuzzyCompare(title.width, title.implicitWidth, 1);
        }
    }
}
