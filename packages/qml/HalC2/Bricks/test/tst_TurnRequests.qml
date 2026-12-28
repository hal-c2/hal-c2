// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_TurnRequests.qml
import QtQuick
import QtQuick.Controls
import QtTest
import HalC2.Shell
import HalC2.Bricks

Item {
    id: test

    width: 900
    height: 400

    readonly property var fake: Shell

    TurnRequests {
        id: requests

        width: parent.width
    }

    TestCase {
        name: "TurnRequests"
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

        function ask(fields) {
            const question = Object.assign({ id: "q", header: "Token", question: "What is it?", options: [] }, fields);
            Shell.state = Object.assign({}, Shell.state, {
                composer: { target: "t1" },
                turn: {
                    kind: "thread", threadKey: "t1", approvals: [], queue: [],
                    questions: [{ requestId: "r-" + JSON.stringify(fields), canRespond: true, responding: false, questions: [question] }]
                }
            });
            test.fake.dispatchedActions = [];
            tryVerify(() => find(requests, "questionAnswer-q") !== null);
            return find(requests, "questionAnswer-q");
        }

        function sent(action) {
            return test.fake.dispatchedActions.filter(item => item.action === action).map(item => item.payload);
        }

        function type(field, text) {
            field.forceActiveFocus();
            for (const letter of text) keyClick(letter);
        }

        function test_aSecretIsHiddenAndStaysInItsField() {
            const field = ask({ secret: true });
            type(field, " hunter ");
            compare(field.echoMode, TextInput.Password);
            compare(find(requests, "questionAttach-q").visible, false);
            // What the shell holds goes to the draft when the question closes.
            compare(sent("composer.question.type"), []);
            requests.submit();
            compare(sent("composer.question.answer")[0].answers, { q: " hunter " });
        }

        function test_aQueuedMessageSaysTheModeItRunsIn() {
            const entry = (id, mode) => ({ runId: id, messageId: "m-" + id, text: id, attachments: [], interactionMode: mode });
            Shell.state = Object.assign({}, Shell.state, {
                composer: { target: "t1" },
                turn: {
                    kind: "thread", threadKey: "t1", approvals: [], questions: [],
                    queue: [entry("a", "plan"), entry("b", "default"), entry("c", ""),
                        Object.assign(entry("", "plan"), { messageId: "m-d", pending: true })]
                }
            });
            tryVerify(() => find(requests, "queueMode-a") !== null);
            compare(find(requests, "queueMode-a").text, "Plan");
            compare(find(requests, "queueMode-b").text, "Build");
            compare(find(requests, "queueMode-m-d").text, "Plan");
            for (const id of ["a", "b", "m-d"])
                compare(find(requests, "queueMode-" + id).visible, true);
            // One in the thread's own mode, or that names none, says nothing.
            compare(find(requests, "queueMode-c").visible, false);
        }

        function test_anotherAnswerShowsAndIsHeldForTheDraft() {
            const field = ask({});
            type(field, "blue ");
            compare(field.echoMode, TextInput.Normal);
            compare(find(requests, "questionAttach-q").visible, true);
            compare(sent("composer.question.type").pop().text, "blue ");
            requests.submit();
            compare(sent("composer.question.answer")[0].answers, { q: "blue" });
        }
    }
}
