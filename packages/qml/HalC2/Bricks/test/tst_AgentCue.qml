// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_AgentCue.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

// What the user sees of an agent in a browser tab: a badge while it acts, its
// pointer at the page point it acted on, and a click's one ring, only when
// motion is allowed (features/preview/automation.feature).
Item {
    width: 800
    height: 600

    AgentCue {
        id: cue

        anchors.fill: parent
    }

    TestCase {
        name: "AgentCue"
        when: windowShown

        function find(name) {
            return findChild(cue, name);
        }

        function click(x, y) {
            cue.entry = { label: "Agent is using this tab", operation: "click", pointer: { x: x, y: y } };
        }

        function init() {
            // Ends a ring the last test started.
            Terminals.reduceMotion = true;
            Terminals.reduceMotion = false;
            cue.entry = null;
            cue.pageScale = 1;
        }

        function test_quietWithoutAnAgent() {
            verify(!find("agentCueBadge").visible);
            verify(!find("agentCuePointer").visible);
            compare(find("agentCueRipple").opacity, 0);
        }

        function test_badgeWhileActing() {
            click(100, 40);
            verify(find("agentCueBadge").visible);
            cue.entry = { pointer: { x: 100, y: 40 } };
            verify(!find("agentCueBadge").visible);
            verify(find("agentCuePointer").visible);
        }

        function test_pointerAtThePagePoint() {
            Terminals.reduceMotion = true;
            cue.pageScale = 2;
            click(100, 40);
            const pointer = find("agentCuePointer");
            compare(pointer.x + pointer.width / 2, 200);
            compare(pointer.y + pointer.height / 2, 80);
        }

        function test_userInControlDimsThePointer() {
            Terminals.reduceMotion = true;
            cue.entry = { pointer: { x: 10, y: 10 }, userInControl: true };
            compare(find("agentCuePointer").opacity, 0.25);
        }

        function test_aClickRingsOnceAtItsPoint() {
            const ripple = find("agentCueRipple");
            cue.pageScale = 2;
            click(50, 60);
            compare(ripple.x + ripple.width / 2, 100);
            compare(ripple.y + ripple.height / 2, 120);
            let rings = 0;
            let last = 0;
            for (let waited = 0; waited < 1200; waited += 20) {
                if (last === 0 && ripple.opacity > 0)
                    rings++;
                last = ripple.opacity;
                wait(20);
            }
            compare(rings, 1);
            compare(ripple.opacity, 0);
        }

        function test_onlyAClickRings() {
            cue.entry = { label: "Agent is using this tab", operation: "scroll", pointer: { x: 50, y: 50 } };
            wait(60);
            compare(find("agentCueRipple").opacity, 0);
        }

        function test_noRingWithReducedMotion() {
            Terminals.reduceMotion = true;
            click(10, 10);
            wait(60);
            compare(find("agentCueRipple").opacity, 0);
        }

        function test_reducedMotionEndsARunningRing() {
            const ripple = find("agentCueRipple");
            click(50, 50);
            tryVerify(() => ripple.opacity > 0, 300);
            Terminals.reduceMotion = true;
            compare(ripple.opacity, 0);
            wait(60);
            compare(ripple.opacity, 0);
        }
    }
}
