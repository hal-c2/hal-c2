// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Mobile/test/tst_RenameThreadDialog.qml
import QtQuick
import QtTest
import HalC2.Mobile
import HalC2.Shell

// The dialog between the workspace's states: the layout holding it is built
// again on a switch to the desktop layout and back, while the workspace keeps
// counting its rename requests, and the workspace may move to another thread
// under it.
Item {
    id: test

    // Untyped: the build checks tests against the app's own Shell, which
    // doesn't keep what was dispatched.
    readonly property var fake: Shell

    width: 412
    height: 800

    Component {
        id: rename

        RenameThreadDialog {}
    }

    TestCase {
        name: "RenameThreadDialog"
        when: windowShown

        function ask(id, title, key = "env-1:t1") {
            Shell.state = {
                workspace: {
                    renameRequestId: id,
                    threadKey: key,
                    threadTitle: title,
                    isDraft: false
                }
            };
        }

        function cleanup() {
            Shell.state = {};
            test.fake.dispatchedActions = [];
        }

        function test_a_request_made_before_the_dialog_stays_answered() {
            ask(1, "Fix login");
            const dialog = createTemporaryObject(rename, test);
            wait(0);
            verify(!dialog.visible, "the dialog opened for an old request");
        }

        function test_a_new_request_opens_a_rebuilt_dialog() {
            ask(1, "Fix login");
            const dialog = createTemporaryObject(rename, test);
            ask(2, "Fix logout");
            tryVerify(() => dialog.opened);
            compare(findChild(dialog.contentItem, "renameThreadTitle").text, "Fix logout");
        }

        function test_the_first_request_opens_the_dialog() {
            Shell.state = {};
            const dialog = createTemporaryObject(rename, test);
            ask(1, "Fix login");
            tryVerify(() => dialog.opened);
        }

        // A snooze waiting for its answer when Rename opened moves the window
        // on to the next thread.
        function test_a_rename_reaches_the_thread_it_was_opened_on() {
            Shell.state = {};
            const dialog = createTemporaryObject(rename, test);
            ask(1, "Fix login");
            tryVerify(() => dialog.opened);
            ask(1, "Tidy up", "env-2:t2");
            const field = findChild(dialog.contentItem, "renameThreadTitle");
            verify(dialog.opened, "the dialog went");
            compare(field.text, "Fix login");
            field.text = "Fix OAuth login";
            dialog.accept();
            const sent = test.fake.dispatchedActions.filter(a => a.action === "workspace.rename");
            compare(sent.length, 1);
            compare(sent[0].payload.threadKey, "env-1:t1");
            compare(sent[0].payload.title, "Fix OAuth login");
        }
    }
}
