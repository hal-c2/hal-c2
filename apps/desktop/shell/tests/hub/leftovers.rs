//! A shell that ends gives back what it took, as every hub test relies on:
//! hundreds of shells start in one process, some tests a hundred each.

use hal_c2_shell::Launch;
use hal_c2_shell::controller;
use serde_json::json;

use crate::Hub;

/// Each way a test starts a shell, over a config directory it watches.
#[test]
fn a_shell_that_ends_leaves_nothing_behind() {
    let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let launch = || Launch {
        config_dir: Some(home.path().to_owned()),
        ..Launch::default()
    };
    Hub::with(launch()).ends();
    Hub::clustered().ends();
    Hub::here(launch()).ends();

    // Used: a page whose calls go unanswered, and a second window.
    let hub = Hub::here(launch());
    drop(hub.window());
    hub.dispatch("settings.navigate", json!({"to": "/settings/general"}));
    controller::set_window_opener(&hub.engine, |_, _| {});
    controller::open_window(&hub.engine, Some("two")).expect("a second window");
    hub.ends();
}
