// Run from a hal-c2 checkout:
//   ljos test packages/qml/HalC2/Bricks/test/tst_changedFilesTree.qml
import QtQuick
import QtTest
import "../js/changedFilesTree.js" as ChangedFilesTree

// The Changes tree of a turn's diff
// (features/source-control/checkpoint-diffs.feature): git writes "/" on every
// platform, so that is the only separator, and a backslash is part of a POSIX
// file's name.
TestCase {
    name: "ChangedFilesTree"

    function file(path) {
        return { path: path, additions: 1, deletions: 0 };
    }

    // "<kind> <depth> <path>" per row, so a split shows up as extra rows.
    function shape(files, allExpanded, overrides) {
        return ChangedFilesTree.rows(files, allExpanded, overrides ?? {})
            .map(row => row.kind + " " + row.depth + " " + row.path);
    }

    function test_backslash_stays_one_file_data() {
        return [
            {
                tag: "backslash in a root file's name",
                files: [file("weird\\name.ts")],
                rows: ["file 0 weird\\name.ts"]
            },
            {
                tag: "backslash in a file under a folder",
                files: [file("src/a\\b.ts")],
                rows: ["directory 0 src", "file 1 src/a\\b.ts"]
            },
            {
                tag: "a name that is only backslashes",
                files: [file("\\\\")],
                rows: ["file 0 \\\\"]
            },
            {
                tag: "a Windows-looking name is still one POSIX file",
                files: [file("C:\\Users\\me\\notes.txt")],
                rows: ["file 0 C:\\Users\\me\\notes.txt"]
            }
        ];
    }

    function test_backslash_stays_one_file(data) {
        compare(shape(data.files, true), data.rows);
    }

    // A backslash is not a folder, so the tree stays flat for it.
    function test_hasFolders_data() {
        return [
            { tag: "flat", files: [file("cart.ts")], folders: false },
            { tag: "backslash only", files: [file("weird\\name.ts")], folders: false },
            { tag: "slash", files: [file("src/cart.ts")], folders: true },
            { tag: "one of several", files: [file("a\\b.ts"), file("src/c.ts")], folders: true }
        ];
    }

    function test_hasFolders(data) {
        compare(ChangedFilesTree.hasFolders(data.files), data.folders);
    }

    // The rest of the shape the brick relies on, so the split change is
    // bounded: folders before files, a lone folder joined to its child, and
    // the lines of a folder's files counted into it.
    function test_folders_before_files() {
        compare(shape([file("z.ts"), file("src/cart.ts")], true),
                ["directory 0 src", "file 1 src/cart.ts", "file 0 z.ts"]);
    }

    function test_single_child_folders_join() {
        const rows = ChangedFilesTree.rows([file("src/cart/index.ts")], true, {});
        compare(rows.length, 2);
        compare(rows[0].name, "src/cart");
        compare(rows[0].path, "src/cart");
    }

    function test_folder_counts_its_files() {
        const rows = ChangedFilesTree.rows(
            [{ path: "src/a.ts", additions: 2, deletions: 3 },
             { path: "src/b.ts", additions: 4, deletions: 5 }], true, {});
        compare(rows[0].kind, "directory");
        compare(rows[0].additions, 6);
        compare(rows[0].deletions, 8);
    }

    function test_collapsed_folder_hides_its_files() {
        compare(shape([file("src/cart.ts")], false), ["directory 0 src"]);
        compare(shape([file("src/cart.ts")], false, { "src": true }),
                ["directory 0 src", "file 1 src/cart.ts"]);
    }
}
