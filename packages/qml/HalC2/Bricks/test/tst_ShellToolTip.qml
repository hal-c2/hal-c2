// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_ShellToolTip.qml
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Templates as T
import QtTest
import HalC2.Shell
import HalC2.Bricks

// The attached tooltip is one for the whole window (ShellWindow): the
// connection notice's markup and a plain control's text take turns in it. A
// thread's row has one of its own.
Item {
    id: test

    width: 600
    height: 400

    readonly property var fake: Shell
    property string branch: ""

    // As ShellWindow hands it over.
    ShellToolTip {
        id: look

        tip: test.T.ToolTip.toolTip
    }

    ConnectionNotice {
        id: notice

        x: 40
        y: 40
    }

    AbstractButton {
        id: plain

        x: 40
        y: 200
        width: 120
        height: 30
        hoverEnabled: true
        ToolTip.visible: hovered
        ToolTip.delay: 300
        ToolTip.text: test.branch
    }

    // Its preview is a tip of its own, dressed by a ShellToolTip of its own.
    SidebarThreadRow {
        id: row

        readonly property double now: Date.parse("2026-12-22T17:00:00Z")

        y: 300
        width: 400
        height: implicitHeight
        active: false
        projectName: "shop"
        ageNow: now
        item: ({ threadId: "t", title: test.branch, branch: test.branch, state: "", updatedAt: "2026-12-22T16:00:00Z", preview: { project: "shop", branch: test.branch, activity: "" } })
    }

    // What a label is as wide as when it reads as typed.
    Text {
        id: typed

        visible: false
        text: test.branch
        textFormat: Text.PlainText
        font: look.label.font
    }

    TestCase {
        name: "ShellToolTip"
        when: windowShown

        function init() {
            test.branch = "<b>x</b>";
            test.fake.state = Object.assign({}, test.fake.state, {
                connection: { phase: "offline", title: "Offline", detail: "No answer from <i>desk</i> & co", settling: false, versionWarning: null }
            });
            mouseMove(test, 1, 1);
            tryVerify(() => notice.visible);
        }

        function cleanup() {
            mouseMove(test, 1, 1);
            tryVerify(() => !look.tip.visible);
            test.fake.state = Object.assign({}, test.fake.state, { connection: null });
        }

        function point(item) {
            mouseMove(item, item.width / 2 - 1, item.height / 2);
            mouseMove(item, item.width / 2, item.height / 2);
            tryVerify(() => look.tip.visible && look.tip.parent === item);
        }

        function chip() {
            return notice.children.find(child => child.objectName === "connectionNoticeButton");
        }

        // The notice's lines are drawn as such, with no tag shown.
        function seesNotice() {
            point(chip());
            compare(look.label.text, notice.tip);
            compare(look.label.textFormat, Text.StyledText);
            compare(look.label.lineCount, 2);
        }

        function seesBranch() {
            point(plain);
            compare(look.label.text, "<b>x</b>");
            compare(look.label.textFormat, Text.PlainText);
            compare(look.label.implicitWidth, typed.implicitWidth);
        }

        function test_the_notice_and_a_plain_control_take_turns() {
            seesNotice();
            seesBranch();
            seesNotice();
            seesBranch();
        }

        // Its own tags are the only ones: what the notice names is escaped.
        function test_a_name_in_the_notice_is_no_markup() {
            verify(notice.tip.startsWith("<b>Offline</b><br>"));
            verify(notice.tip.includes("No answer from &lt;i&gt;desk&lt;/i&gt; &amp; co"));
            verify(!notice.tip.includes("<i>"));
        }

        function test_a_rows_own_tip_is_plain() {
            mouseMove(row, 60, row.height / 2);
            mouseMove(row, 61, row.height / 2);
            tryVerify(() => row.previewCard?.visible ?? false);
            const label = row.previewCard.contentItem;
            compare(label.objectName, "toolTipLabel");
            verify(label.text.endsWith("<b>x</b>\nshop\n<b>x</b>"), label.text);
            compare(label.textFormat, Text.PlainText);
            verify(label.implicitWidth >= typed.implicitWidth);
        }
    }
}
