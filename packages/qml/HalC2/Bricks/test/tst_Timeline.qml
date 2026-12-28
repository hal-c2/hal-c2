// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_Timeline.qml
import QtQuick
import QtTest
import HalC2.Bricks

Item {
    id: test

    width: 700
    height: 500

    ListModel {
        id: rows

        property string status: "live"
        property bool hasEarlier: false
        property bool loadingEarlier: false
        property int asked: 0

        function loadEarlier() {
            asked += 1;
            loadingEarlier = true;
        }

        // What find in thread asks the shell's model.
        function indexOf(rowId) {
            for (let i = 0; i < count; i++)
                if (get(i).rowId === rowId)
                    return i;
            return -1;
        }
        function reveal(entryId) {
            return indexOf(entryId) >= 0 ? entryId : "";
        }
        function entryFrom(index) {
            return get(index).rowId;
        }
        function matchesIn(text, query) {
            const start = text.indexOf(query);
            return start < 0 ? [] : [{ start: start, length: query.length }];
        }

        // The shell's model copies a message by its row.
        function copy(rowId) {
            return "";
        }
    }

    // Another thread's rows.
    ListModel {
        id: other

        property string status: "live"
        property bool hasEarlier: true
        property bool loadingEarlier: false
        property int asked: 0

        function loadEarlier() {
            asked += 1;
            loadingEarlier = true;
        }
    }

    Rectangle {
        id: before

        activeFocusOnTab: true
        height: 1
        width: 1
    }

    Timeline {
        id: timeline

        alwaysShowMeta: false
        anchors.fill: parent
        model: rows
    }

    SignalSpy {
        id: opened

        signalName: "fileActivated"
        target: timeline
    }

    TestCase {
        name: "Timeline"
        when: windowShown

        function row(author, id, more) {
            return Object.assign({
                kind: "message",
                rowId: id,
                messageId: id,
                text: "",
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
            }, more);
        }

        function init() {
            timeline.model = rows;
            timeline.find = null;
            other.clear();
            other.asked = 0;
            other.loadingEarlier = false;
            rows.clear();
            rows.status = "live";
            rows.hasEarlier = false;
            rows.loadingEarlier = false;
            rows.asked = 0;
            rows.append(row("user", "ask", { text: "Fix the tax line" }));
            rows.append(row("assistant", "answer", { text: "Done." }));
            before.forceActiveFocus(Qt.TabFocusReason);
            tryVerify(() => find(timeline, "copyMessage") !== null);
            mouseMove(test, 0, 0);
        }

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

        function actions(item) {
            const found = item.messageAction === true && item.visible ? [item] : [];
            return found.concat(...Array.from(item.children, child => actions(child)));
        }

        function focused() {
            return test.Window.activeFocusItem;
        }

        function shownOpacity(item) {
            let opacity = 1;
            for (let at = item; at && at !== timeline; at = at.parent)
                opacity *= at.opacity;
            return opacity;
        }

        function test_actions_wait_for_the_pointer_or_the_keyboard() {
            const copy = find(timeline, "copyMessage");
            compare(shownOpacity(copy), 0);
            keyClick(Qt.Key_Tab);
            verify(find(timeline, "timelineFocus").visible);
            tryVerify(() => shownOpacity(copy) === 1);
        }

        function test_tab_walks_the_actions_and_leaves() {
            keyClick(Qt.Key_Tab);
            const names = [];
            for (let i = 0; i < 12; i++) {
                keyClick(Qt.Key_Tab);
                if (focused()?.messageAction !== true)
                    break;
                names.push(focused().Accessible.name);
                tryVerify(() => shownOpacity(focused()) === 1);
            }
            verify(names.includes("Copy your message from 10:41"), names.join());
            verify(names.includes("Copy reply from 10:41"), names.join());
            tryVerify(() => shownOpacity(find(timeline, "copyMessage")) === 0);
        }

        function test_enter_presses_the_action() {
            keyClick(Qt.Key_Tab);
            keyClick(Qt.Key_Tab);
            const copy = focused();
            compare(copy.objectName, "copyMessage");
            keyClick(Qt.Key_Return);
            compare(copy.copied, true);
        }

        // A long conversation: Tab stays with the messages in view.
        function test_tab_skips_the_messages_out_of_view() {
            for (let i = 0; i < 20; i++)
                rows.append(row("assistant", "more" + i, { text: "Line one.\n\nLine two." }));
            wait(50);
            keyClick(Qt.Key_Tab);
            let stops = 0;
            for (; stops < 60; stops++) {
                keyClick(Qt.Key_Tab);
                if (focused()?.messageAction !== true)
                    break;
                const top = focused().mapToItem(timeline, 0, 0).y;
                verify(top >= 0 && top + focused().height <= timeline.height, "at " + top);
            }
            verify(stops > 0 && stops < 20, stops + " stops");
        }

        // Scrolled away from the end, "Scroll to end" covers the last lines.
        function test_tab_skips_the_actions_under_scroll_to_end() {
            for (let i = 0; i < 20; i++)
                rows.append(row("assistant", "more" + i, { text: "Line one.\n\nLine two." }));
            wait(50);
            const band = find(timeline, "jumpToLatestBand");
            keyClick(Qt.Key_Tab);
            let covered = 0;
            for (let i = 0; i < 30; i++) {
                mouseWheel(timeline, 300, 100, 0, 15);
                wait(20);
                if (!band.visible)
                    continue;
                for (const button of actions(timeline)) {
                    const bottom = button.mapToItem(timeline, 0, button.height).y;
                    const under = bottom > band.y && bottom <= timeline.height;
                    covered += under ? 1 : 0;
                    verify(!under || !button.activeFocusOnTab, "under the band at " + bottom);
                }
            }
            verify(covered > 0, "nothing scrolled under the band");
        }

        function texts(item) {
            const own = item.visible && typeof item.text === "string" ? [item.text] : [];
            return own.concat(...Array.from(item.children, child => texts(child)));
        }

        function changed(more) {
            rows.clear();
            rows.append(row("assistant", "answer", Object.assign({
                text: "Done.",
                files: [{ path: "a.txt", additions: 3, deletions: 1 }, { path: "b.txt", additions: 4, deletions: 2 }]
            }, more)));
        }

        function test_changed_files_are_counted_from_the_list() {
            changed({});
            tryVerify(() => texts(timeline).includes("2 changed files"));
            verify(texts(timeline).includes("+7"));
            verify(texts(timeline).includes("-3"));
        }

        // The MC lists only the first files of a turn that changed very many.
        function test_changed_files_count_the_ones_not_listed() {
            changed({ filesTotal: { count: 15000, additions: 14999, deletions: 1 } });
            tryVerify(() => texts(timeline).includes("15000 changed files"));
            verify(texts(timeline).includes("+14999"));
            verify(texts(timeline).includes("-1"));
        }

        function more() {
            return find(timeline, "moreChangedFiles");
        }

        // Two files are sent; the totals say how many the turn changed.
        function missing(count) {
            changed({ filesTotal: { count: 2 + count, additions: 70, deletions: 30 } });
            tryVerify(() => find(timeline, "changedFile") !== null);
        }

        function test_changed_files_say_nothing_when_none_are_missing() {
            missing(0);
            verify(!more().visible);
            changed({});
            tryVerify(() => find(timeline, "changedFile") !== null);
            verify(!more().visible);
        }

        function test_changed_files_say_one_more_is_in_the_full_diff() {
            missing(1);
            tryVerify(() => texts(timeline).includes("1 more file in the full diff"));
            compare(more().Accessible.name, "1 more file in the full diff");
        }

        // The line follows the files and opens the turn's diff, as "Open diff" does.
        function test_the_files_not_listed_open_the_full_diff() {
            missing(50);
            tryVerify(() => texts(timeline).includes("50 more files in the full diff"));
            const line = more();
            const last = find(timeline, "changedFile");
            verify(line.mapToItem(timeline, 0, 0).y > last.mapToItem(timeline, 0, 0).y);
            opened.clear();
            mouseClick(line);
            compare(opened.count, 1);
            compare(Array.from(opened.signalArguments[0]).join(), ",diff,answer");

            before.forceActiveFocus(Qt.TabFocusReason);
            const reached = [];
            for (let i = 0; i < 12 && focused() !== line; i++) {
                keyClick(Qt.Key_Tab);
                reached.push(focused()?.objectName);
            }
            compare(focused(), line);
            verify(reached.includes("openTurnDiff"), reached.join());
            keyClick(Qt.Key_Return);
            compare(opened.count, 2);
            compare(Array.from(opened.signalArguments[1]).join(), ",diff,answer");
        }

        function test_a_click_in_the_conversation_does_not_show_every_action() {
            keyClick(Qt.Key_Tab);
            before.forceActiveFocus(Qt.TabFocusReason);
            mouseClick(timeline, 5, 480);
            mouseMove(test, 0, 0);
            tryVerify(() => shownOpacity(find(timeline, "copyMessage")) === 0);
        }

        // A long thread at its end, the keyboard on it.
        function openLong() {
            for (let i = 0; i < 40; i++)
                rows.append(row("assistant", "loaded" + i, { text: "Loaded " + i }));
            const view = find(timeline, "timelineRows");
            timeline.scrollToEnd();
            tryVerify(() => view.following && view.nearEnd() && view.contentHeight > view.height);
            view.forceActiveFocus(Qt.TabFocusReason);
            wait(50);
            return view;
        }

        function page(ids) {
            rows.loadingEarlier = false;
            for (const id of ids)
                rows.insert(0, row("assistant", id, { text: "Earlier " + id }));
        }

        function atStart(view) {
            return Math.abs(view.contentY - view.originY + view.topMargin) < 1;
        }

        function test_home_loads_page_after_page_then_goes_to_the_first_message() {
            const view = openLong();
            rows.hasEarlier = true;
            keyClick(Qt.Key_Home);
            compare(rows.asked, 1);
            wait(50);
            verify(view.nearEnd(), "the view waits where it is");
            page(["a1", "a2", "a3"]);
            tryCompare(rows, "asked", 2);
            verify(!atStart(view));
            rows.hasEarlier = false;
            page(["b1", "first"]);
            tryVerify(() => atStart(view));
            wait(50);
            verify(atStart(view));
            compare(rows.asked, 2);
            compare(view.following, false);
            keyClick(Qt.Key_End);
            tryVerify(() => view.following && view.nearEnd());
        }

        function test_home_from_the_middle_goes_to_the_first_message() {
            const view = openLong();
            keyClick(Qt.Key_PageUp);
            compare(view.following, false);
            rows.hasEarlier = true;
            keyClick(Qt.Key_Home);
            rows.hasEarlier = false;
            page(["a1", "a2", "first"]);
            tryVerify(() => atStart(view));
            wait(50);
            verify(atStart(view));
        }

        function test_what_gives_up_home_data() {
            return [
                { tag: "End", stop: () => keyClick(Qt.Key_End) },
                { tag: "the wheel", stop: () => mouseWheel(timeline, 300, 100, 0, 60) },
                { tag: "find opening", stop: () => { timeline.find = { query: "", entryId: "", occurrence: 0, reveal: 0 }; } },
                { tag: "find opening on words not here", stop: () => { timeline.find = { query: "zzz", entryId: "", occurrence: 0, reveal: 0 }; } },
                { tag: "the MC refusing", stop: () => { rows.status = "unreachable"; rows.loadingEarlier = false; } }
            ];
        }

        function test_what_gives_up_home(data) {
            const view = openLong();
            rows.hasEarlier = true;
            keyClick(Qt.Key_Home);
            compare(rows.asked, 1);
            data.stop();
            wait(50);
            rows.status = "live";
            page(["a1", "a2", "a3"]);
            wait(100);
            compare(rows.asked, 1);
            verify(!atStart(view));
        }

        function test_home_with_find_open_gives_up_for_other_words() {
            const found = query => ({ query: query, entryId: "", occurrence: 0, reveal: 0 });
            timeline.find = found("");
            const view = openLong();
            rows.hasEarlier = true;
            keyClick(Qt.Key_Home);
            compare(rows.asked, 1);
            timeline.find = found("zzz");
            page(["a1", "a2", "a3"]);
            wait(100);
            compare(rows.asked, 1);
            verify(!atStart(view));
        }

        function test_home_goes_on_when_find_closes() {
            timeline.find = { query: "zzz", entryId: "", occurrence: 0, reveal: 0 };
            const view = openLong();
            rows.hasEarlier = true;
            keyClick(Qt.Key_Home);
            timeline.find = null;
            rows.hasEarlier = false;
            page(["a1", "first"]);
            tryVerify(() => atStart(view));
        }

        // A kept copy of the thread's newest turns shows while it loads.
        function test_home_on_a_thread_still_loading_waits_for_it() {
            const view = openLong();
            rows.status = "loading";
            rows.hasEarlier = true;
            keyClick(Qt.Key_Home);
            wait(50);
            compare(rows.asked, 0);
            verify(view.nearEnd(), "the view waits where it is");
            rows.status = "live";
            tryCompare(rows, "asked", 1);
            rows.hasEarlier = false;
            page(["a1", "a2", "first"]);
            tryVerify(() => atStart(view));
            wait(50);
            verify(atStart(view));
        }

        function test_home_before_any_row_is_here_waits_for_the_thread() {
            const view = openLong();
            rows.clear();
            rows.status = "loading";
            keyClick(Qt.Key_Home);
            for (let i = 0; i < 40; i++)
                rows.append(row("assistant", "loaded" + i, { text: "Loaded " + i }));
            rows.hasEarlier = true;
            wait(50);
            rows.status = "live";
            tryCompare(rows, "asked", 1);
            rows.hasEarlier = false;
            page(["a1", "a2", "first"]);
            tryVerify(() => atStart(view));
        }

        function test_what_gives_up_home_while_loading_data() {
            return [
                { tag: "End", stop: () => keyClick(Qt.Key_End) },
                { tag: "the wheel", stop: () => mouseWheel(timeline, 300, 100, 0, 60) },
                { tag: "find", stop: () => { timeline.find = { query: "Loaded", entryId: "loaded39", occurrence: 0, reveal: 1 }; } },
                { tag: "another thread", stop: () => { timeline.model = other; } },
                { tag: "the MC refusing", stop: () => { rows.status = "unreachable"; } }
            ];
        }

        function test_what_gives_up_home_while_loading(data) {
            const view = openLong();
            rows.status = "loading";
            rows.hasEarlier = true;
            for (let i = 0; i < 40; i++)
                other.append(row("assistant", "other" + i, { text: "Other " + i }));
            keyClick(Qt.Key_Home);
            verify(timeline.seekingStart);
            data.stop();
            wait(50);
            verify(!timeline.seekingStart);
            timeline.model = rows;
            rows.status = "live";
            wait(100);
            compare(rows.asked, 0);
            compare(other.asked, 0);
            verify(!atStart(view));
        }
    }
}
