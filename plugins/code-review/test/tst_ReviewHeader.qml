// Run from a hal-c2 checkout, with QT_QPA_PLATFORM=offscreen:
//   qmltestrunner -import apps/desktop/shell/tests/imports -import packages/qml \
//     -input plugins/code-review/test
import QtQuick
import QtTest
import "../ui" as Parts

Item {
    id: test

    // The page has a `plugin` of its own, which hides the id below.
    readonly property QtObject host: plugin

    width: 900
    height: 700

    // The plugin object a review thread's header gets, with the MC part faked: the
    // thread's review waits to be published, and `preview` says what would be posted.
    QtObject {
        id: plugin

        function watch(topic, callback, environment) {
            callback({
                "thread-1": {
                    key: "acme/api#13",
                    number: 13,
                    title: "Limits",
                    repository: "acme/api",
                    status: "waiting",
                    verdict: "comment",
                    version: "v1"
                }
            });
            return 1;
        }

        function unwatch(id) {
        }

        function call(method, input, callback, environment) {
            callback({
                version: "v1",
                verdict: "comment",
                body: "Two findings.",
                comments: []
            }, null);
        }
    }

    Loader {
        id: loader

        width: test.width

        active: false
        sourceComponent: Parts.ReviewHeader {
            plugin: test.host
            thread: ({
                    id: "thread-1",
                    environmentId: "local"
                })
        }
    }

    TestCase {
        name: "ReviewHeader"
        when: windowShown

        function find(name) {
            return findChild(loader.item, name);
        }

        function init() {
            loader.active = false;
            loader.active = true;
            tryVerify(() => loader.status === Loader.Ready && find("codeReviewPublish")?.visible === true);
        }

        // The confirmation takes the keyboard: Escape closes it, and focus goes back
        // to what opened it.
        function test_the_confirmation_takes_the_keyboard_and_escape_closes_it() {
            const publish = find("codeReviewPublish");
            publish.forceActiveFocus();
            mouseClick(publish);
            const confirmation = find("codeReviewConfirmPublish");
            tryVerify(() => confirmation.opened);
            tryVerify(() => confirmation.activeFocus, 1000, "the confirmation has no keyboard focus");

            keyClick(Qt.Key_Escape);
            tryVerify(() => !confirmation.visible, 1000, "Escape did not close the confirmation");
            tryVerify(() => publish.activeFocus, 1000, "focus did not go back to the publish button");
        }
    }
}
