// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_GitActions.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

Item {
    id: test

    width: 900
    height: 700

    GitActions {
        id: actions
    }

    // Every action the brick asked the shell for.
    property var sent: []

    Connections {
        target: Shell
        function onActionRequested(action, payload) {
            test.sent.push({ action: action, payload: payload });
        }
    }

    TestCase {
        name: "GitActions"
        when: windowShown

        readonly property var dialog: findChild(actions, "commitDialog")

        // Publishes the checkout with these changed files, each a path or a row.
        function list(files) {
            Shell.state = Object.assign({}, Shell.state, {
                git: {
                    available: true,
                    isRepo: true,
                    busy: false,
                    quickAction: { label: "Commit", disabledReason: null, kind: "run_action" },
                    menu: [],
                    hints: [],
                    isDefaultRef: false,
                    files: files.map(file => Object.assign({ insertions: 3, deletions: 1 }, typeof file === "string" ? { path: file } : file))
                }
            });
        }

        function init() {
            test.sent = [];
        }

        function cleanup() {
            dialog.close();
            tryCompare(dialog, "opened", false);
        }

        function review(files) {
            list(files);
            dialog.reset();
            dialog.open();
            tryCompare(dialog, "opened", true);
        }

        function box(path) {
            let found = null;
            tryVerify(() => (found = findChild(dialog.contentItem, "fileCheck-" + path)) !== null, 5000, path + " is listed");
            return found;
        }

        function click(name) {
            const button = findChild(dialog.contentItem, name);
            waitForRendering(dialog.contentItem);
            mouseClick(button);
        }

        function tick(path) {
            const check = box(path);
            waitForRendering(dialog.contentItem);
            mouseClick(check);
        }

        // What Commit sends as the files to commit.
        function commit() {
            click("commitSelected");
            compare(test.sent.length, 1);
            compare(test.sent[0].action, "git.commit");
            return JSON.stringify(test.sent[0].payload.filePaths);
        }

        // Leaves the first of `before` out, then commits once the changes are `after`.
        function commitAfter(before, after, toggled) {
            review(before);
            tick(typeof before[0] === "string" ? before[0] : before[0].path);
            list(after);
            if (toggled !== undefined)
                tick(toggled);
            return commit();
        }

        function test_a_file_left_out_is_not_committed() {
            review(["src/cart.ts", "src/tax.ts"]);
            tick("src/tax.ts");
            compare(commit(), JSON.stringify(["src/cart.ts"]));
        }

        function test_nothing_left_out_names_no_file() {
            review(["src/cart.ts", "src/tax.ts"]);
            compare(commit(), "null");
        }

        function test_a_new_file_is_in() {
            compare(commitAfter(["src/tax.ts", "src/cart.ts"], ["src/tax.ts", "src/cart.ts", "src/total.ts"]), JSON.stringify(["src/cart.ts", "src/total.ts"]));
        }

        function test_a_file_stays_out_when_its_folder_is_one_row() {
            compare(commitAfter(["new/key.pem", "src/tax.ts"], ["new/", "src/tax.ts"]), JSON.stringify(["src/tax.ts"]));
        }

        function test_a_folder_row_holding_a_file_left_out_is_unticked() {
            review(["new/key.pem", "src/tax.ts"]);
            tick("new/key.pem");
            list(["new/", "src/tax.ts"]);
            compare(box("new/").checked, false);
            compare(box("src/tax.ts").checked, true);
        }

        function test_a_folders_files_stay_out_when_listed_one_by_one() {
            compare(commitAfter(["new/", "src/tax.ts"], ["new/a.ts", "new/key.pem", "src/tax.ts"]), JSON.stringify(["src/tax.ts"]));
        }

        function test_one_file_of_a_folder_left_out_is_put_back() {
            compare(commitAfter(["new/", "src/tax.ts"], ["new/a.ts", "new/key.pem", "src/tax.ts"], "new/a.ts"), JSON.stringify(["new/a.ts", "src/tax.ts"]));
        }

        function test_a_folder_is_put_back_with_the_file_left_out_of_it() {
            compare(commitAfter(["new/key.pem", "src/tax.ts"], ["new/", "src/tax.ts"], "new/"), "null");
        }

        function test_a_file_stays_out_when_it_is_renamed() {
            compare(commitAfter(["src/cart.ts", "src/tax.ts"], [{ path: "src/basket.ts", previousPath: "src/cart.ts" }, "src/tax.ts"]), JSON.stringify(["src/tax.ts"]));
        }

        // It could change again before the MC stages the files.
        function test_the_files_are_named_when_the_one_left_out_is_gone() {
            compare(commitAfter(["src/cart.ts", "src/tax.ts"], ["src/tax.ts"]), JSON.stringify(["src/tax.ts"]));
        }

        function test_a_file_stays_out_when_it_drops_off_the_list_and_comes_back() {
            review(["src/cart.ts", "src/tax.ts"]);
            tick("src/cart.ts");
            list(["src/tax.ts"]);
            list(["src/cart.ts", "src/tax.ts"]);
            compare(box("src/cart.ts").checked, false);
            compare(commit(), JSON.stringify(["src/tax.ts"]));
        }

        function test_with_every_file_left_out_nothing_is_committed() {
            review(["src/cart.ts"]);
            tick("src/cart.ts");
            compare(findChild(dialog.contentItem, "commitSelected").enabled, false);
            compare(findChild(dialog.contentItem, "commitNewBranch").enabled, false);
        }

        function test_the_choice_holds_for_one_commit() {
            review(["src/cart.ts", "src/tax.ts"]);
            tick("src/cart.ts");
            dialog.close();
            tryCompare(dialog, "opened", false);
            review(["src/cart.ts", "src/tax.ts"]);
            compare(box("src/cart.ts").checked, true);
            compare(commit(), "null");
        }
    }
}
