// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_SnoozeOptionsSettings.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

Item {
    id: test

    width: 600
    height: 600

    SnoozeOptionsSettings {
        id: page

        anchors.fill: parent
    }

    TestCase {
        name: "SnoozeOptionsSettings"
        when: windowShown

        function holding(labels, editing, adding) {
            Shell.state = Object.assign({}, Shell.state, {
                snoozeOptions: {
                    ready: true,
                    options: labels.map(label => ({ label: label })),
                    max: 8,
                    custom: true,
                    editing: editing,
                    adding: adding,
                    status: "",
                    error: false
                }
            });
        }

        function field() {
            return findChild(page, "snoozeOptionText");
        }

        function cleanup() {
            holding([], -1, false);
        }

        // Review of hal-c2#3641: another device saving remakes the rows, and
        // the option being changed keeps what was typed into it.
        function test_a_half_typed_change_survives_another_device_saving() {
            holding(["In 1 hour", "Tomorrow at 09:00"], 0, false);
            tryVerify(() => field() !== null);
            compare(field().text, "In 1 hour");
            field().selectAll();
            field().forceActiveFocus();
            keyClick(Qt.Key_I);
            keyClick(Qt.Key_N);
            compare(field().text, "in");

            holding(["In 1 hour", "Tomorrow at 09:00", "In 2 hours"], 0, false);
            tryVerify(() => field() !== null);
            compare(field().text, "in");
        }

        function test_a_half_typed_new_option_survives_another_device_saving() {
            holding(["In 1 hour"], -1, true);
            tryVerify(() => field() !== null);
            compare(field().text, "");
            field().forceActiveFocus();
            keyClick(Qt.Key_I);
            compare(field().text, "i");

            holding(["In 1 hour", "In 2 hours"], -1, true);
            tryVerify(() => field() !== null);
            compare(field().text, "i");
        }

        function test_changing_another_option_starts_from_its_label() {
            holding(["In 1 hour", "Tomorrow at 09:00"], 0, false);
            tryVerify(() => field() !== null);
            field().forceActiveFocus();
            keyClick(Qt.Key_X);
            holding(["In 1 hour", "Tomorrow at 09:00"], -1, false);
            tryVerify(() => field() === null);
            holding(["In 1 hour", "Tomorrow at 09:00"], 1, false);
            tryVerify(() => field() !== null);
            compare(field().text, "Tomorrow at 09:00");
        }
    }
}
