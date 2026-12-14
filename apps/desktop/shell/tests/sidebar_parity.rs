//! Regressions ported from apps/mobile-qt's `tst_SidebarTreeRegression.cpp`.

use hal_c2_shell::sidebar_model::reorder_projects;

fn keys(keys: &[&str]) -> Vec<String> {
    keys.iter().map(|k| (*k).to_owned()).collect()
}

/// `draggedFolderIsTheTargets`: a folder that is both dragged and a target
/// (a project of several folders) is not a drop on itself, so the dragged
/// "a" lands below "b" and the target "c" stays last.
#[test]
fn a_dragged_folder_that_is_the_targets_still_moves_the_others() {
    let order = keys(&["a", "b", "c"]);
    let next = reorder_projects(&order, &keys(&["a", "c"]), &keys(&["c"]));
    assert_eq!(next, keys(&["b", "a", "c"]));
}
