// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_PullRequestReviewPanel.qml
import QtQuick
import QtTest
import HalC2.Bricks

Item {
    id: test

    width: 440
    height: 420

    QtObject {
        id: review

        property bool busy: false
        property string codeMessage: ""
        property string codeStatus: "ready"
        property var conversation: []
        property var detail: ({
                title: "Fix the tax line",
                state: "open",
                url: "",
                body: "",
                author: "",
                checks: [],
                labels: [],
                reviewers: []
            })
        property string message: ""
        property var model: null
        property bool online: true
        property string problem: ""
        property string status: "ready"
        property var threads: null
    }

    PullRequestReviewPanel {
        id: panel

        anchors.fill: parent
        section: "conversation"
        source: review
    }

    TestCase {
        name: "PullRequestReviewPanel"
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

        // A host's rate limit refusing a refresh took the pull request off the screen.
        function test_a_failed_refresh_keeps_what_was_read_and_says_why() {
            const stale = find(panel, "reviewStale");
            const conversation = find(panel, "reviewConversation");
            verify(!stale.visible);
            for (const field of ["message", "codeMessage"]) {
                review[field] = "GitLab's API rate limit was reached.";
                verify(stale.visible, field);
                compare(stale.text, "GitLab's API rate limit was reached. The pull request shows as last read.");
                verify(conversation.visible);
                review[field] = "";
                verify(!stale.visible, field);
            }
        }

        // It ran over the buttons below it and out of the panel.
        function test_a_long_reply_scrolls_in_its_box() {
            const reply = find(panel, "reviewReply");
            const submit = find(panel, "reviewSubmit");
            reply.forceActiveFocus();
            for (let i = 0; i < 25; i++) {
                keyClick(Qt.Key_A);
                keyClick(Qt.Key_Return);
            }
            // A letter, because Return alone stops one line short: hal-c2/ljos-ui#1649.
            keyClick(Qt.Key_B);
            const buttons = submit.mapToItem(panel, 0, 0).y;
            verify(buttons + submit.height <= panel.height, "the buttons end at " + (buttons + submit.height));
            const caret = reply.mapToItem(panel, 0, reply.cursorRectangle.y + reply.cursorRectangle.height).y;
            verify(caret < buttons, "the caret is at " + caret + ", the buttons at " + buttons);
        }
    }
}
