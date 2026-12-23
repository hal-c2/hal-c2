// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_AgentCue.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

// What the user sees of an agent in a browser tab: a badge while it acts, its
// pointer at the page point it acted on, and one ring as each click lands and
// for nothing else, only when motion is allowed
// (features/preview/automation.feature).
Item {
    width: 800
    height: 600

    AgentCue {
        id: cue

        anchors.fill: parent
    }

    // The host's activity by tab, and a cue bound to one tab of it, as
    // BrowserPanel binds its own.
    QtObject {
        id: host

        property var activity: ({})
    }

    Component {
        id: boundCue

        AgentCue {
            entry: host.activity["tab-1"] ?? null
        }
    }

    TestCase {
        name: "AgentCue"
        when: windowShown

        function find(name) {
            return findChild(cue, name);
        }

        // An agent's click as the host publishes it: the action starts with
        // the pointer where it was, moves it, and then the click lands.
        function click(x, y) {
            const clicks = cue.entry?.clicks ?? 0;
            change({ label: "Agent is using this tab", operation: "click" });
            change({ pointer: { x: x, y: y } });
            change({ clicks: clicks + 1, clicked: { x: x, y: y } });
        }

        // Publishes the entry with `fields` changed: a new object, its
        // pointer too, as each of the host's is.
        function change(fields) {
            cue.entry = JSON.parse(JSON.stringify(Object.assign({}, cue.entry, fields)));
        }

        // How many rings show in the next `ms`.
        function ringsWithin(ripple, ms) {
            let rings = 0;
            let last = 0;
            for (let waited = 0; waited < ms; waited += 20) {
                if (last === 0 && ripple.opacity > 0)
                    rings++;
                last = ripple.opacity;
                wait(20);
            }
            return rings;
        }

        // What the host publishes next, every entry a new object.
        function publish(activity) {
            host.activity = JSON.parse(JSON.stringify(activity));
        }

        function init() {
            // Ends a ring the last test started.
            Terminals.reduceMotion = true;
            Terminals.reduceMotion = false;
            cue.entry = null;
            cue.pageScale = 1;
            host.activity = {};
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
            compare(ringsWithin(ripple, 1200), 1);
            compare(ripple.opacity, 0);
        }

        function test_twoClicksAtOnePointRingTwice() {
            const ripple = find("agentCueRipple");
            click(50, 60);
            compare(ringsWithin(ripple, 600), 1);
            click(50, 60);
            compare(ringsWithin(ripple, 600), 1);
            // The mark faded, and the count with it.
            cue.entry = { pointer: { x: 50, y: 60 }, userInControl: false };
            compare(ringsWithin(ripple, 100), 0);
            click(50, 60);
            compare(ringsWithin(ripple, 600), 1);
        }

        // A link: its page is gone, and the pointer with it, before the host
        // hears that the click landed.
        function test_aClickThatLeavesThePageRingsWhereItLanded() {
            const ripple = find("agentCueRipple");
            cue.pageScale = 2;
            const here = { label: "Agent is using this tab", operation: "click" };
            cue.entry = Object.assign({ pointer: { x: 50, y: 60 } }, here);
            cue.entry = here;
            cue.entry = Object.assign({ clicks: 1, clicked: { x: 50, y: 60 } }, here);
            compare(ripple.x + ripple.width / 2, 100);
            compare(ripple.y + ripple.height / 2, 120);
            compare(ringsWithin(ripple, 600), 1);
            verify(!find("agentCuePointer").visible);
        }

        // The entry still holds where the last action was (hal-c2/hal-c2#3766).
        function test_aClickThatHasNotLandedDoesNotRing() {
            const ripple = find("agentCueRipple");
            cue.entry = { pointer: { x: 10, y: 10 }, userInControl: false };
            cue.entry = { label: "Agent is using this tab", operation: "click", pointer: { x: 10, y: 10 } };
            compare(ringsWithin(ripple, 100), 0);
            cue.entry = { label: "Agent is using this tab", operation: "click", pointer: { x: 90, y: 90 } };
            compare(ringsWithin(ripple, 100), 0);
        }

        function test_theUserTakingOverDoesNotRing() {
            const ripple = find("agentCueRipple");
            click(50, 60);
            compare(ringsWithin(ripple, 600), 1);
            change({ userInControl: true });
            compare(ringsWithin(ripple, 100), 0);
            change({ userInControl: false });
            compare(ringsWithin(ripple, 100), 0);
        }

        function test_anotherTabsClickDoesNotRingHere() {
            const bound = createTemporaryObject(boundCue, cue.parent);
            const ripple = findChild(bound, "agentCueRipple");
            const here = { label: "Agent is using this tab", operation: "click", pointer: { x: 5, y: 5 } };
            publish({ "tab-1": here });
            Object.assign(here, { clicks: 1, clicked: here.pointer });
            publish({ "tab-1": here });
            compare(ringsWithin(ripple, 600), 1);
            publish({ "tab-1": here, "tab-2": here });
            publish({ "tab-1": here, "tab-2": Object.assign({}, here, { clicks: 2 }) });
            compare(ringsWithin(ripple, 100), 0);
        }

        function test_aTabShownAfterItsClickDoesNotRingForIt_data() {
            return [{ tag: "made after it", hidden: false }, { tag: "hidden during it", hidden: true }];
        }

        function test_aTabShownAfterItsClickDoesNotRingForIt(data) {
            const here = { label: "Agent is using this tab", operation: "click", pointer: { x: 5, y: 5 } };
            let bound = null;
            if (data.hidden) {
                publish({ "tab-1": here });
                bound = createTemporaryObject(boundCue, cue.parent, { visible: false });
                wait(20);
            }
            Object.assign(here, { clicks: 1, clicked: here.pointer });
            publish({ "tab-1": here });
            if (data.hidden)
                bound.visible = true;
            else
                bound = createTemporaryObject(boundCue, cue.parent);
            const ripple = findChild(bound, "agentCueRipple");
            compare(ringsWithin(ripple, 100), 0);
            verify(findChild(bound, "agentCuePointer").visible);
            // The next one is the user's to see.
            here.clicks = 2;
            publish({ "tab-1": here });
            compare(ringsWithin(ripple, 600), 1);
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
