// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_KeyGrip.qml
import QtQuick
import QtTest
import HalC2.Bricks

Item {
    id: test

    width: 200
    height: 200

    KeyGrip {
        id: grip

        name: "Resize"
        activeFocusOnTab: true
        width: 4
        height: 100
    }

    SignalSpy {
        id: moved

        target: grip
        signalName: "moved"
    }
    SignalSpy {
        id: jumped

        target: grip
        signalName: "jumped"
    }

    TestCase {
        name: "KeyGrip"
        when: windowShown

        function init() {
            grip.alongX = true;
            grip.alongY = false;
            grip.forceActiveFocus();
            moved.clear();
            jumped.clear();
        }

        function test_arrows_along_the_axis_step() {
            keyClick(Qt.Key_Right);
            keyClick(Qt.Key_Left);
            compare(moved.count, 2);
            compare(moved.signalArguments[0], [1, 0]);
            compare(moved.signalArguments[1], [-1, 0]);
        }

        function test_shift_steps_five_times() {
            keyClick(Qt.Key_Right, Qt.ShiftModifier);
            compare(moved.signalArguments[0], [5, 0]);
        }

        function test_arrows_across_the_axis_are_left_alone() {
            keyClick(Qt.Key_Down);
            keyClick(Qt.Key_Up);
            compare(moved.count, 0);
        }

        function test_vertical_grip_takes_up_and_down() {
            grip.alongX = false;
            grip.alongY = true;
            keyClick(Qt.Key_Down);
            keyClick(Qt.Key_Left);
            compare(moved.count, 1);
            compare(moved.signalArguments[0], [0, 1]);
        }

        function test_home_and_end_jump_to_the_limits() {
            keyClick(Qt.Key_Home);
            keyClick(Qt.Key_End);
            compare(jumped.count, 2);
            compare(jumped.signalArguments[0], [false]);
            compare(jumped.signalArguments[1], [true]);
        }

        function test_focus_shows_a_ring() {
            const ring = findChild(grip, "keyGripRing");
            verify(grip.activeFocus);
            verify(ring.visible);
            grip.focus = false;
            test.forceActiveFocus();
            verify(!ring.visible);
        }
    }
}
