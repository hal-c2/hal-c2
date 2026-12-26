// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_ThreadFind.qml
import QtQuick
import QtTest
import HalC2.Shell
import HalC2.Bricks

// Find in thread as ThreadView sets it up: the bar over the timeline, both on
// the shell's `threadFind`.
Item {
    id: test

    width: 640
    height: 480

    readonly property var find: Shell.state.threadFind ?? null
    property var sent: []
    property var readings: []

    Connections {
        target: Shell
        ignoreUnknownSignals: true
        function onActionRequested(action, payload) {
            test.sent = test.sent.concat([action + (payload.text !== undefined ? " " + payload.text : "")]);
        }
    }

    // A thread's rows, the newest `rows.count` of `earlier` and themselves.
    ListModel {
        id: rows

        property string status: "live"
        property bool hasEarlier: false
        property bool loadingEarlier: false
        property int asked: 0

        function copy(rowId) {
            return "";
        }
        function indexOf(rowId) {
            for (let i = 0; i < count; ++i) {
                if (get(i).rowId === rowId)
                    return i;
            }
            return -1;
        }
        function reveal(entryId) {
            return indexOf(entryId) >= 0 ? entryId : "";
        }
        function entryFrom(index) {
            return index < count ? get(index).rowId : "";
        }
        function matchesIn(text, query) {
            const found = [];
            const at = text.toLowerCase();
            const wanted = query.toLowerCase();
            for (let i = at.indexOf(wanted); i >= 0; i = at.indexOf(wanted, i + wanted.length))
                found.push({ start: i, length: wanted.length });
            return found;
        }
        function loadEarlier() {
            asked += 1;
            loadingEarlier = true;
        }
    }

    TextInput {
        id: before

        width: 10
        height: 10
        activeFocusOnTab: true
    }

    FindBar {
        id: bar

        anchors.top: parent.top
        width: parent.width
        height: visible ? implicitHeight : 0
        visible: test.find !== null
    }

    Timeline {
        id: timeline

        anchors.top: bar.bottom
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        model: rows
        find: test.find
        onFindReading: (query, entryId, occurrence) => test.readings = test.readings.concat([[query, entryId, occurrence]])
    }

    function show(more) {
        Shell.state = Object.assign({}, Shell.state, {
            threadFind: more === null ? null : Object.assign({
                threadKey: "env:thread",
                query: "",
                total: null,
                index: null,
                entryId: null,
                occurrence: 0,
                reveal: 0,
                focus: 1,
                error: "",
                outdated: false
            }, test.find ?? {}, more)
        });
    }

    function row(author, id, text) {
        return {
            kind: "message",
            rowId: id,
            messageId: id,
            text: text,
            time: "10:41",
            status: "",
            streaming: false,
            expanded: false,
            meta: true,
            files: [],
            entries: [],
            attachments: [],
            attribution: "",
            author: author,
            title: "",
            statusLabel: "",
            marker: "",
            hiddenCount: 0,
            icon: "",
            intent: ""
        };
    }

    // `name` in what is drawn under `item`, all of them.
    function all(item, name) {
        const own = item.objectName === name && item.visible ? [item] : [];
        return own.concat(...Array.from(item.children, child => all(child, name)));
    }

    function reset(count) {
        show(null);
        // Another thread: the timeline remembers how tall each row was.
        timeline.model = null;
        rows.clear();
        rows.status = "live";
        rows.hasEarlier = false;
        rows.loadingEarlier = false;
        rows.asked = 0;
        for (let i = 0; i < count; ++i)
            rows.append(row("assistant", "answer" + i, "Line one of " + i + ".\n\nLine two."));
        timeline.model = rows;
        timeline.scrollToEnd();
        test.sent = [];
        test.readings = [];
    }

    TestCase {
        name: "FindBar"
        when: windowShown

        function init() {
            test.reset(1);
            before.forceActiveFocus();
        }

        function part(name) {
            return test.all(bar, name)[0] ?? null;
        }

        function test_it_takes_focus_and_gives_it_back() {
            test.show({ query: "tax" });
            tryVerify(() => part("findField")?.activeFocus === true);
            compare(part("findField").selectedText, "tax");
            keyClick(Qt.Key_Escape);
            compare(before.activeFocus, true);
            compare(test.sent, ["threadFind.close"]);
        }

        // Asked for again while it is open, from its field or elsewhere.
        function test_asked_again_it_selects_what_it_looks_for() {
            test.show({ query: "tax" });
            tryVerify(() => part("findField")?.activeFocus === true);
            part("findField").deselect();
            test.show({ focus: 2 });
            tryCompare(part("findField"), "selectedText", "tax");
            part("findField").deselect();
            keyClick(Qt.Key_F, Qt.ControlModifier);
            compare(part("findField").selectedText, "tax");
            keyClick(Qt.Key_Escape);
            compare(before.activeFocus, true);
        }

        function test_typing_and_the_ways_on_and_back() {
            test.show({});
            tryVerify(() => part("findField")?.activeFocus === true);
            compare(part("findNext").enabled, false);
            keyClick("t");
            compare(test.sent, ["threadFind.type t"]);
            test.show({ query: "t", total: 3, index: 1 });
            keyClick(Qt.Key_Return);
            keyClick(Qt.Key_Return, Qt.ShiftModifier);
            mouseClick(part("findNext"));
            mouseClick(part("findPrevious"));
            compare(test.sent.slice(1), ["threadFind.next", "threadFind.previous", "threadFind.next", "threadFind.previous"]);
        }

        function test_it_says_how_many_there_are_data() {
            return [
                { tag: "not known yet", total: null, index: null, said: "" },
                { tag: "none", total: 0, index: null, said: "No results" },
                { tag: "third of seven", total: 7, index: 3, said: "3/7" }
            ];
        }

        function test_it_says_how_many_there_are(data) {
            test.show({ query: "tax", total: data.total, index: data.index });
            tryVerify(() => (part("findCount")?.text ?? "") === data.said);
        }

        // Next tries a failed call again; an MC that is too old has none.
        function test_it_says_what_is_wrong() {
            test.show({ query: "tax", error: "The connection was lost" });
            tryVerify(() => part("findProblem") !== null);
            verify(part("findProblem").text.includes("The connection was lost"));
            compare(part("findNext").enabled, true);
            test.show({ error: "", outdated: true });
            tryVerify(() => part("findProblem").text.includes("Update HAL-C2"));
            compare(part("findNext").enabled, false);
            compare(part("findPrevious").enabled, false);
        }
    }

    TestCase {
        name: "TimelineFind"
        when: windowShown

        function init() {
            // What an earlier test scrolled comes to rest.
            tryVerify(() => !rowsView().moving);
            test.reset(1);
        }

        function rowsView() {
            return test.all(timeline, "timelineRows")[0];
        }
        function marks(name) {
            return test.all(timeline, name);
        }

        // What of `edit` a mark lies over.
        function under(mark) {
            const edit = mark.parent;
            const line = mark.y + mark.height / 2;
            return edit.getText(edit.positionAt(mark.x + 1, line), edit.positionAt(mark.x + mark.width - 1, line));
        }

        function test_every_match_on_screen_is_marked() {
            rows.append(test.row("user", "ask", "Fix the tax line"));
            rows.append(test.row("assistant", "told", "The **tax** is in `tax.ts`:\n\n```\nconst tax = 1;\n```\n\n- a list with tax"));
            test.show({ query: "tax", total: 5, index: 3, entryId: "told", occurrence: 1, reveal: 1 });
            tryVerify(() => marks("findMatch").length === 4 && marks("findMatchSelected").length === 1);
            for (const mark of marks("findMatch").concat(marks("findMatchSelected")))
                compare(under(mark).toLowerCase(), "tax");
            // The selected one is the reply's second: the file's name.
            const selected = marks("findMatchSelected")[0];
            const at = selected.parent.positionAt(selected.x + 1, selected.y + 2);
            compare(selected.parent.getText(at, at + 4), "tax.");

            test.show({ index: 4, occurrence: 2, reveal: 2 });
            tryVerify(() => marks("findMatchSelected")[0]?.parent.getText(0, 9) === "const tax");
            compare(marks("findMatch").length, 4);
            test.show(null);
            tryVerify(() => marks("findMatch").length === 0 && marks("findMatchSelected").length === 0);
        }

        // One match over the end of a line has a mark on each.
        function test_a_match_over_two_lines_is_marked_on_both() {
            const words = "verylongword".repeat(3);
            const text = Array(12).fill(words).join(" ");
            rows.append(test.row("assistant", "long", text));
            test.show({ query: text, total: 1, index: 1, entryId: "long", occurrence: 0, reveal: 1 });
            tryVerify(() => marks("findMatchSelected").length > 1);
            const tops = marks("findMatchSelected").map(mark => mark.y);
            compare(new Set(tops).size, tops.length);
            for (const mark of marks("findMatchSelected"))
                verify(mark.width > 0 && mark.x + mark.width <= mark.parent.width + 1, mark.x + "+" + mark.width);
        }

        // The MC counts markdown a reader does not see as typed.
        function test_a_match_that_is_not_drawn_marks_nothing_and_shows_its_message() {
            test.reset(30);
            rows.setProperty(3, "text", "Some *single* word");
            timeline.scrollToEnd();
            wait(50);
            test.show({ query: "*single*", total: 1, index: 1, entryId: "answer3", occurrence: 0, reveal: 1 });
            tryVerify(() => shown("Some single word"));
            wait(50);
            compare(marks("findMatch").length + marks("findMatchSelected").length, 0);
        }

        // Whether a text with `words` is drawn in the timeline's view.
        function shown(words) {
            return edits(timeline).some(edit => {
                const top = edit.mapToItem(timeline, 0, 0).y;
                return edit.getText(0, edit.length).includes(words) && top >= 0 && top < timeline.height;
            });
        }

        function edits(item) {
            const own = item.visible && typeof item.getText === "function" ? [item] : [];
            return own.concat(...Array.from(item.children, child => edits(child)));
        }

        function page(ids) {
            rows.loadingEarlier = false;
            for (const id of ids)
                rows.insert(0, test.row("assistant", id, "Earlier: " + id));
        }

        function test_it_loads_page_after_page_until_the_match_is_there() {
            test.reset(30);
            rows.hasEarlier = true;
            wait(50);
            compare(rows.asked, 0);
            test.show({ query: "wanted", total: 1, index: 1, entryId: "wanted", occurrence: 0, reveal: 1 });
            tryCompare(rows, "asked", 1);
            wait(50);
            compare(rows.asked, 1);
            page(["a1", "a2", "a3"]);
            tryCompare(rows, "asked", 2);
            page(["wanted", "b1", "b2"]);
            tryVerify(() => shown("Earlier: wanted"));
            tryVerify(() => marks("findMatchSelected").length === 1);
            const top = marks("findMatchSelected")[0].mapToItem(timeline, 0, 0).y;
            verify(top >= 0 && top < timeline.height, "at " + top);
        }

        function test_what_ends_the_loading_data() {
            return [
                { tag: "the user scrolls", stop: () => mouseWheel(timeline, 300, 100, 0, 60) },
                { tag: "the bar closes", stop: () => test.show(null) },
                { tag: "the query changes", stop: () => test.show({ query: "other", total: null, index: null, entryId: null }) },
                { tag: "a space is typed after the query", stop: () => test.show({ query: "wanted " }) },
                { tag: "another thread opens", stop: () => timeline.model = null }
            ];
        }

        function test_what_ends_the_loading(data) {
            test.reset(30);
            rows.hasEarlier = true;
            test.show({ query: "wanted", total: 1, index: 1, entryId: "wanted", occurrence: 0, reveal: 1 });
            tryCompare(rows, "asked", 1);
            data.stop();
            wait(50);
            page(["a1", "a2", "a3"]);
            wait(100);
            compare(rows.asked, 1);
        }

        // Its entry is gone: nothing goes on being asked for.
        function test_a_thread_without_the_entry_gives_up() {
            test.reset(30);
            rows.hasEarlier = true;
            test.show({ query: "wanted", total: 1, index: 1, entryId: "wanted", occurrence: 0, reveal: 1 });
            tryCompare(rows, "asked", 1);
            rows.hasEarlier = false;
            page(["a1"]);
            wait(50);
            compare(timeline.seeking, "");
            compare(rows.asked, 1);
        }

        function test_the_match_stays_in_place_while_the_agent_writes_data() {
            return [{ tag: "at rest" }, { tag: "gone to while the view still moves", wheel: true }];
        }
        function test_the_match_stays_in_place_while_the_agent_writes(data) {
            test.reset(30);
            wait(50);
            if (data.wheel) {
                mouseWheel(timeline, 300, 100, 0, 120);
                verify(rowsView().moving);
            }
            test.show({ query: "one of 27", total: 1, index: 1, entryId: "answer27", occurrence: 0, reveal: 1 });
            tryVerify(() => marks("findMatchSelected").length === 1);
            wait(50);
            const top = marks("findMatchSelected")[0].mapToItem(timeline, 0, 0).y;
            rows.insert(0, test.row("assistant", "early", "Came late"));
            for (let i = 0; i < 5; ++i) {
                rows.append(test.row("assistant", "new" + i, "More.\n\nAnd more."));
                wait(20);
            }
            const now = () => marks("findMatchSelected")[0].mapToItem(timeline, 0, 0).y;
            verify(Math.abs(now() - top) < 1, top + " became " + now());
            // Nor when a message in view above it grows.
            const above = rows.indexOf("answer26");
            rows.setProperty(above, "text", Array(4).fill("And there is more.").join("\n\n"));
            wait(100);
            verify(Math.abs(now() - top) < 1, top + " became " + now() + " under a longer message");
        }

        function test_closing_leaves_the_view_where_it_is() {
            test.reset(3);
            rows.append(test.row("assistant", "long", Array(60).fill("A line.").join("\n\n") + "\n\nThe tax.\n\n" + Array(60).fill("A line.").join("\n\n")));
            wait(50);
            test.show({ query: "tax", total: 1, index: 1, entryId: "long", occurrence: 0, reveal: 1 });
            tryVerify(() => marks("findMatchSelected").length === 1);
            wait(50);
            const view = rowsView();
            const at = view.contentY;
            test.show(null);
            wait(50);
            compare(view.contentY, at);
            // Nor does it go anywhere as the agent goes on.
            const long = rows.indexOf("long");
            rows.setProperty(long, "text", rows.get(long).text + "\n\nAnd more.");
            wait(100);
            compare(view.contentY, at);
        }

        // Another letter unselects the match for a moment: output that comes
        // then, or after, moves nothing until the bar closes.
        function test_editing_the_query_near_the_end_does_not_follow_again() {
            test.reset(30);
            wait(50);
            const view = rowsView();
            const more = id => {
                rows.append(test.row("assistant", id, "More.\n\nAnd more.\n\nAnd more."));
                wait(100);
            };
            test.show({ query: "one of 29", total: 1, index: 1, entryId: "answer29", occurrence: 0, reveal: 1 });
            tryVerify(() => marks("findMatchSelected").length === 1);
            wait(50);
            verify(view.nearEnd());
            const at = view.contentY;
            test.show({ query: "one of 29.", total: null, index: null, entryId: null });
            more("new0");
            compare(view.contentY, at);
            test.show({ query: "", total: null });
            more("new1");
            compare(view.contentY, at);
            // The user may go to the end at any time, and is followed there.
            timeline.scrollToEnd();
            wait(50);
            verify(view.contentY > at);
            more("new2");
            verify(view.nearEnd(), "followed after Scroll to end");
            // Closed near the end, it follows as it did before.
            test.show({ query: "more", total: 1, index: 1, entryId: "new2", occurrence: 0, reveal: 2 });
            tryVerify(() => marks("findMatchSelected").length === 1);
            wait(50);
            test.show({ query: "more!", total: 0, index: null, entryId: null });
            verify(view.nearEnd());
            test.show(null);
            more("new3");
            verify(view.nearEnd(), "followed once the bar closed");
        }

        // One the user left a little above the end stays where they left it.
        function test_closing_a_bar_that_found_nothing_changes_nothing() {
            test.reset(30);
            wait(50);
            const view = rowsView();
            view.following = false;
            verify(view.nearEnd());
            const at = view.contentY;
            test.show({ query: "nowhere", total: 0 });
            test.show(null);
            rows.append(test.row("assistant", "new", "More."));
            wait(100);
            compare(view.contentY, at);
        }

        function test_a_new_query_starts_where_the_user_is_reading() {
            rows.clear();
            rows.append(test.row("assistant", "long", Array(60).fill("A line with tax.").join("\n\n")));
            timeline.scrollToEnd();
            wait(50);
            mouseWheel(timeline, 300, 100, 0, 600);
            wait(50);
            test.show({ query: "tax" });
            compare(test.readings.length, 1);
            compare(test.readings[0][0], "tax");
            compare(test.readings[0][1], "long");
            const above = test.readings[0][2];
            verify(above > 10 && above < 60, above + " above");
            // The match it names is the first in view.
            test.show({ total: 60, index: above + 1, entryId: "long", occurrence: above, reveal: 1 });
            tryVerify(() => marks("findMatchSelected").length === 1);
            const top = marks("findMatchSelected")[0].mapToItem(timeline, 0, 0).y;
            verify(top >= 0 && top < 60, "at " + top);
        }

        // It draws nothing over and over while it only stands open.
        function test_marks_are_reused() {
            rows.append(test.row("assistant", "told", "tax tax tax"));
            test.show({ query: "ta", total: 3, index: 1, entryId: "told", occurrence: 0, reveal: 1 });
            tryVerify(() => marks("findMatch").length === 2);
            const first = marks("findMatchSelected")[0];
            test.show({ query: "tax", reveal: 2 });
            tryVerify(() => marks("findMatchSelected")[0]?.width > 0 && marks("findMatch").length === 2);
            compare(marks("findMatchSelected")[0], first);
        }
    }
}
