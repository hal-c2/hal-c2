// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_PullRequestReviewPanel.qml
import QtQuick
import QtQuick.Controls.Basic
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
                reviewers: [],
                verdicts: ["comment", "approve", "request-changes"]
            })
        property string key: "github.com/acme/shop#42"
        property string message: ""
        property var model: null
        property bool online: true
        property string problem: ""
        property string status: "ready"
        property var threads: null
        property string verdict: ""
        property var sent: []

        signal posted(string key, string body)

        function submitReview(verdict, body) {
            sent = [verdict, body];
            return true;
        }
        function comment(body) {
            sent = ["comment-only", body];
            return true;
        }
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

        // The kinds of review the button's menu offers, once it is open.
        function offered() {
            mouseClick(find(panel, "reviewSubmit"));
            return ["comment", "approve", "request-changes"].map(verdict => find(panel.Overlay.overlay, `reviewVerdict-${verdict}`)).filter(row => row?.visible);
        }

        function init() {
            find(panel, "reviewReply").clear();
            review.sent = [];
            review.verdict = "";
        }

        // It was cleared on the press, so a review the host refused was lost.
        function test_what_was_written_stays_until_the_host_has_it() {
            const reply = find(panel, "reviewReply");
            reply.text = "Name it";
            const row = offered().find(row => row.text === "Request changes");
            mouseClick(row);
            compare(review.sent, ["request-changes", "Name it"]);
            compare(reply.text, "Name it");
            // Refused, it is still there to send again, its verdict checked.
            review.verdict = "request-changes";
            compare(offered().filter(row => row.current).map(row => row.text), ["Request changes"]);
            keyClick(Qt.Key_Escape);
            review.posted(review.key, "Name it");
            compare(reply.text, "");

            reply.text = "Looks good";
            mouseClick(find(panel, "reviewComment"));
            compare(review.sent, ["comment-only", "Looks good"]);
            compare(reply.text, "Looks good");
            // Written on since it was sent: that is not what the host has.
            reply.text = "Looks good to me";
            review.posted(review.key, "Looks good");
            compare(reply.text, "Looks good to me");
        }

        // The words for one pull request were left in the field for the next.
        function test_a_reply_stays_with_its_pull_request() {
            const reply = find(panel, "reviewReply");
            const first = review.key;
            reply.text = "For the first";
            review.key = "github.com/acme/shop#43";
            compare(reply.text, "");
            reply.text = "For the second";
            review.key = first;
            compare(reply.text, "For the first");
            review.key = "github.com/acme/shop#43";
            compare(reply.text, "For the second");
            // Posted while another shows, it is gone when its own does again.
            review.posted(first, "For the first");
            compare(reply.text, "For the second");
            review.key = first;
            compare(reply.text, "");
        }

        function test_only_the_kinds_of_review_the_host_takes_are_offered() {
            const all = review.detail;
            const submit = find(panel, "reviewSubmit");
            review.detail = Object.assign({}, all, {
                verdicts: ["comment", "approve"]
            });
            compare(offered().map(row => row.text), ["Comment", "Approve"]);
            keyClick(Qt.Key_Escape);
            review.detail = Object.assign({}, all, {
                verdicts: []
            });
            verify(!submit.visible);
            review.detail = all;
            verify(submit.visible);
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
