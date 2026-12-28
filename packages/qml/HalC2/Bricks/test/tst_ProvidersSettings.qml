// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_ProvidersSettings.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

Item {
    id: test

    // The test's own Shell, which records what is asked of it.
    readonly property var fake: Shell

    width: 700
    height: 900

    Component {
        id: component

        ProvidersSettings {
            anchors.fill: parent
        }
    }

    TestCase {
        name: "ProvidersSettings"
        when: windowShown

        function variable(id, name) {
            return { id: id, name: name, value: "1", sensitive: false, redacted: false, invalid: false, placeholder: "value", notice: "", secret: null };
        }

        function holds(variables) {
            Shell.state = Object.assign({}, Shell.state, {
                providerSettings: {
                    title: "Providers", description: "", status: "ready", health: null, environments: [], refreshing: false, checkedAt: "", environmentId: "e", wizard: null,
                    providers: [{
                        instanceId: "codex", driver: "codex", name: "Codex", badge: "", version: "", headline: "", status: "ready", detail: "", email: "", binary: "", enabled: true, editable: true, custom: false, resettable: false,
                        label: "", placeholder: "Codex", accentColor: "", advisory: null, runtime: null, urlAuth: null, updateError: "", installLabel: "", canUpdate: false, updating: false,
                        account: null,
                        fields: [], secrets: [], takesModels: false, customModels: [], modelPresets: [], copyFrom: [], modelDraft: null, modelError: "", newModel: "", acp: null, variables: variables
                    }]
                }
            });
        }

        function opened(variables) {
            test.fake.dispatchedActions = [];
            holds(variables);
            const page = createTemporaryObject(component, test);
            page.setConfiguring("codex", true);
            tryVerify(() => findChild(page, "variable_" + (variables.length - 1)) !== null);
            return page;
        }

        function nameOf(page, index) {
            return findChild(findChild(page, "variable_" + index), "variableName");
        }

        function valueOf(page, index) {
            return findChild(findChild(page, "variable_" + index), "variableValue");
        }

        // What is half typed stays with its variable, and is saved to it.
        function test_half_typed_text_stays_with_its_variable() {
            const page = opened([variable(1, "ONE"), variable(2, "TWO")]);
            const typed = valueOf(page, 1);
            typed.text = "half typed";

            // Moved, with as many rows as before.
            holds([variable(2, "TWO"), variable(1, "ONE")]);
            tryCompare(nameOf(page, 0), "text", "TWO");
            compare(valueOf(page, 0), typed);
            compare(typed.text, "half typed");
            compare(valueOf(page, 1).text, "1");

            // Another one replaced, and one added before it.
            holds([variable(4, "FOUR"), variable(3, "THREE"), variable(2, "TWO")]);
            compare(valueOf(page, 2), typed);
            compare(typed.text, "half typed");
            compare(nameOf(page, 1).text, "THREE");

            typed.editingFinished();
            const action = test.fake.dispatchedActions[test.fake.dispatchedActions.length - 1];
            compare(action.payload.index, 2);
            compare(action.payload.value, "half typed");
        }

        // A variable that goes takes what was typed over it along.
        function test_a_variable_in_anothers_place_does_not_get_its_text() {
            const page = opened([variable(1, "ONE"), variable(2, "TWO")]);
            valueOf(page, 0).text = "half typed";
            holds([variable(3, "THREE"), variable(2, "TWO")]);
            tryCompare(nameOf(page, 0), "text", "THREE");
            compare(valueOf(page, 0).text, "1");
        }

        // A row keeps its fields as the user renames it.
        function test_a_renamed_row_keeps_its_fields() {
            const page = opened([variable(1, "ONE"), variable(2, "TWO")]);
            const typed = valueOf(page, 0);
            typed.text = "half typed";
            holds([variable(1, "RENAMED"), variable(2, "TWO")]);
            tryCompare(nameOf(page, 0), "text", "RENAMED");
            compare(valueOf(page, 0), typed);
            compare(typed.text, "half typed");
        }
    }
}
