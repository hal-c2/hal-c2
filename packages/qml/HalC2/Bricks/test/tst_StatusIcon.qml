// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_StatusIcon.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

Item {
    id: test

    width: 400
    height: 100

    // Ten rows' icons, as a busy sidebar has them.
    Row {
        id: busy

        visible: false

        Repeater {
            id: icons

            model: 10

            StatusIcon {
                agentState: index % 2 === 0 ? "working" : "queued"
            }
        }
    }

    StatusIcon {
        id: one
    }

    ListModel {
        id: rows
    }

    // Forty agents, half of them working, in a list with room for four of them, as a long
    // sidebar has them.
    Component {
        id: longList

        ListView {
            width: 100
            height: 80
            // Rows are made past what shows, as every list of rows has it.
            cacheBuffer: 200
            model: rows
            delegate: Item {
                id: row

                required property int index

                width: 100
                height: 20

                StatusIcon {
                    objectName: "icon" + row.index
                    agentState: row.index < 20 ? "working" : "done"
                    listRow: row
                }
            }
        }
    }

    SignalSpy {
        id: steps

        target: ActivityBeat
        signalName: "stepChanged"
    }

    Component {
        id: made

        StatusIcon {
            agentState: "working"
        }
    }

    TestCase {
        name: "StatusIcon"
        when: windowShown

        function cleanup() {
            one.agentState = "";
            busy.visible = false;
            Terminals.reduceMotion = false;
        }

        function glyph(icon) {
            return findChild(icon, "statusGlyph");
        }

        // Every state has a word and an icon, so none is told by colour alone.
        function test_every_state_has_a_word_and_an_icon() {
            for (const state of Object.keys(AgentState.table)) {
                verify(AgentState.word(state).length > 0, state);
                verify(AgentState.spoken(state).length > 0, state);
                verify(AgentState.icon(state).length > 0, state);
            }
            compare(AgentState.word("ready"), "");
            compare(AgentState.icon("ready"), "");
            compare(AgentState.motion("ready"), "none");
        }

        // What waits for the person, or is over, never moves.
        function test_only_work_and_what_comes_by_itself_moves() {
            const moves = Object.keys(AgentState.table).filter(state => AgentState.motion(state) !== "none").sort();
            compare(moves.join(" "), "moving preparing queued starting working");
        }

        function test_nothing_ticks_at_rest() {
            for (const state of ["", "ready", "approval", "input", "waiting", "done", "failed"]) {
                one.agentState = state;
                compare(ActivityBeat.moving, 0, state);
                compare(ActivityBeat.timer.running, false, state);
            }
        }

        function test_a_working_icon_turns_and_a_queued_one_breathes() {
            one.agentState = "working";
            compare(ActivityBeat.timer.running, true);
            const from = glyph(one).rotation;
            tryVerify(() => glyph(one).rotation !== from);
            compare(glyph(one).opacity, 1);
            one.agentState = "queued";
            tryVerify(() => glyph(one).opacity < 1);
            // At the end of the breath too the icon stays at 3:1 on the sidebar.
            tryCompare(ActivityBeat, "step", 12);
            fuzzyCompare(glyph(one).opacity, 0.8, 0.001);
            fuzzyCompare(glyph(one).scale, 0.8, 0.001);
            compare(glyph(one).rotation, 0);
        }

        // One clock for all of them: ten step together, ten times a second.
        function test_ten_moving_icons_share_one_beat() {
            busy.visible = true;
            compare(ActivityBeat.moving, 10);
            steps.clear();
            wait(1000);
            verify(steps.count >= 5 && steps.count <= 11, steps.count + " steps in a second");
            compare(glyph(icons.itemAt(0)).rotation, glyph(icons.itemAt(2)).rotation);
            busy.visible = false;
            compare(ActivityBeat.moving, 0);
            compare(ActivityBeat.timer.running, false);
        }

        function test_reduced_motion_holds_every_icon_still() {
            one.agentState = "working";
            Terminals.reduceMotion = true;
            compare(ActivityBeat.timer.running, false);
            compare(glyph(one).rotation, 0);
            compare(glyph(one).name, "circle-dashed");
            one.agentState = "queued";
            compare(glyph(one).opacity, 1);
            Terminals.reduceMotion = false;
            compare(ActivityBeat.timer.running, true);
        }

        // A row the list keeps out of sight still says it is visible: made
        // ahead of the scroll, or kept to be used again.
        function test_only_a_lists_rows_in_view_keep_the_beat_data() {
            return [
                {
                    tag: "new rows",
                    reuse: false
                },
                {
                    tag: "rows used again",
                    reuse: true
                }
            ];
        }

        function test_only_a_lists_rows_in_view_keep_the_beat(data) {
            rows.clear();
            for (let each = 0; each < 40; ++each)
                rows.append({});
            const list = createTemporaryObject(longList, test, {
                reuseItems: data.reuse
            });
            tryCompare(ActivityBeat, "moving", 4);
            // Rows are made past the view.
            tryVerify(() => findChild(list, "icon6") !== null);

            // The rows that work are above the view, then in it again.
            list.contentY = 500;
            tryCompare(ActivityBeat, "moving", 0);
            compare(ActivityBeat.timer.running, false);
            list.contentY = 390;
            tryCompare(ActivityBeat, "moving", 1);
            compare(ActivityBeat.timer.running, true);
            list.contentY = 0;
            tryCompare(ActivityBeat, "moving", 4);
            // A kept row says it is where it last was: here, two of them in view.
            for (const y of [380, 140, 180, 600, 140]) {
                list.contentY = y;
                wait(100);
            }
            compare(ActivityBeat.moving, 4);
            list.contentY = 0;
            tryCompare(ActivityBeat, "moving", 4);
            rows.remove(1, 39);
            tryCompare(ActivityBeat, "moving", 1);
            rows.clear();
            tryCompare(ActivityBeat, "moving", 0);
            list.destroy();
            tryCompare(ActivityBeat, "moving", 0);
        }

        function test_a_moving_icon_that_goes_away_stops_the_beat() {
            const icon = made.createObject(test);
            compare(ActivityBeat.moving, 1);
            icon.destroy();
            tryCompare(ActivityBeat, "moving", 0);
            compare(ActivityBeat.timer.running, false);
        }
    }
}
