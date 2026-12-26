// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_Workspace.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

// The header's title editor while the window moves to another thread: a
// snooze waiting for its answer opens the next one.
Item {
    id: test

    // Untyped: the build checks tests against the app's own Shell, which
    // doesn't keep what was dispatched.
    readonly property var fake: Shell

    width: 1000
    height: 200

    Workspace {
        id: header

        width: parent.width
    }

    TestCase {
        name: "Workspace"
        when: windowShown

        function show(request, key, title) {
            Shell.state = {
                workspace: {
                    threadKey: key,
                    threadTitle: title,
                    renameRequestId: request,
                    isDraft: false,
                    projectTitle: "shop",
                    scripts: [],
                    editors: [],
                    preferredScriptId: null,
                    preferredEditorId: null,
                    git: null
                }
            };
        }

        function cleanup() {
            Shell.state = {};
            test.fake.dispatchedActions = [];
        }

        function test_a_rename_reaches_the_thread_it_was_opened_on() {
            show(0, "env-1:t1", "Fix login");
            show(1, "env-1:t1", "Fix login");
            const editor = findChild(header, "titleEditor");
            tryVerify(() => editor.visible && editor.activeFocus);
            show(1, "env-2:t2", "Tidy up");
            verify(editor.visible, "the editor went");
            compare(editor.text, "Fix login");
            editor.text = "Fix OAuth login";
            keyClick(Qt.Key_Return);
            const sent = test.fake.dispatchedActions.filter(a => a.action === "workspace.rename");
            compare(sent.length, 1);
            compare(sent[0].payload.threadKey, "env-1:t1");
            compare(sent[0].payload.title, "Fix OAuth login");
            verify(!editor.visible);
        }
    }
}
