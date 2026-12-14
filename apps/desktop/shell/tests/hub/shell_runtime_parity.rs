//! What the retired Qt client's tst_ShellRuntime checked of the shell theme
//! file that the other theme tests do not: the window flags a file opts into
//! and the way they reset, and a file that is not JSON.

use std::sync::mpsc;
use std::time::{Duration, Instant};

use hal_c2_shell::Launch;
use serde_json::json;

use crate::Hub;

fn hub() -> (Hub, tempfile::TempDir) {
    let dir = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let hub = Hub::with(Launch {
        config_dir: Some(dir.path().to_owned()),
        ..Launch::default()
    });
    (hub, dir)
}

fn store(hub: &Hub, name: &str) -> String {
    let obj = hub
        .engine
        .singleton::<hal_c2_shell::theme::ThemeStore>()
        .unwrap();
    hub.engine
        .to_js_string(&hub.engine.read_by_name(obj, name))
        .to_string()
}

/// Delivers the watcher's wakes until `until` holds. One deadline bounds the
/// whole wait, so a watcher that never wakes, or wakes without the change
/// ever showing, fails with what the store shows instead of hanging.
fn delivered(hub: &Hub, woken: &mpsc::Receiver<()>, until: impl Fn(&Hub) -> bool) {
    let deadline = Instant::now() + Duration::from_secs(30);
    let mut wakes = 0;
    while !until(hub) {
        let left = deadline.saturating_duration_since(Instant::now());
        if woken.recv_timeout(left).is_err() {
            panic!(
                "the theme never showed the change: {wakes} wakes, loaded {}, lastError {:?}",
                store(hub, "loaded"),
                store(hub, "lastError"),
            );
        }
        wakes += 1;
        hal_c2_shell::theme::deliver(&hub.engine);
    }
}

fn watched(hub: &Hub) -> mpsc::Receiver<()> {
    let (wake, woken) = mpsc::channel();
    hal_c2_shell::theme::set_wake(&hub.engine, move || {
        let _ = wake.send(());
    });
    woken
}

#[test]
fn the_window_flags_a_theme_file_opts_into_reset_when_it_changes_or_goes() {
    let (hub, dir) = hub();
    let woken = watched(&hub);
    let file = dir.path().join("theme.json");
    // Nothing loaded: opaque and framed by the app.
    for (name, value) in [
        ("windowLiquidGlass", "false"),
        ("windowTransparent", "false"),
        ("windowBlur", "false"),
        ("frameless", "true"),
    ] {
        assert_eq!(store(&hub, name), value, "{name} before a file");
    }
    std::fs::write(
        &file,
        json!({"window": {"liquidGlass": true, "transparent": true, "blur": true,
            "frameless": false}})
        .to_string(),
    )
    .unwrap();
    delivered(&hub, &woken, |hub| {
        store(hub, "windowLiquidGlass") == "true"
    });
    assert_eq!(store(&hub, "windowTransparent"), "true");
    assert_eq!(store(&hub, "windowBlur"), "true");
    assert_eq!(store(&hub, "frameless"), "false");
    // A file that no longer asks for them gives them up.
    std::fs::write(&file, json!({"window": {"opacity": 0.5}}).to_string()).unwrap();
    delivered(&hub, &woken, |hub| {
        store(hub, "windowLiquidGlass") == "false"
    });
    assert_eq!(store(&hub, "windowTransparent"), "false");
    assert_eq!(store(&hub, "windowBlur"), "false");
    assert_eq!(store(&hub, "frameless"), "true");
    // Asked for again, then the file goes: the app's own window again.
    std::fs::write(&file, json!({"window": {"liquidGlass": true}}).to_string()).unwrap();
    delivered(&hub, &woken, |hub| {
        store(hub, "windowLiquidGlass") == "true"
    });
    std::fs::remove_file(&file).unwrap();
    delivered(&hub, &woken, |hub| {
        store(hub, "windowLiquidGlass") == "false"
    });
    assert_eq!(store(&hub, "frameless"), "true");
}

#[test]
fn a_theme_file_that_cannot_be_read_or_is_not_json_keeps_the_colours_and_recovers() {
    let (hub, dir) = hub();
    let woken = watched(&hub);
    let file = dir.path().join("theme.json");
    let write = |text: &str| std::fs::write(&file, text).unwrap();
    write(r##"{"colors": {"canvas": "#123456"}, "fonts": {"ui": "Fira Sans"}}"##);
    delivered(&hub, &woken, |hub| store(hub, "loaded") == "true");
    assert_eq!(store(&hub, "fontUi"), "Fira Sans");
    // Not JSON, twice over: it keeps what is drawn and says why. Each is
    // read from a clean state, so its error is its own.
    for broken in ["not json", "[1, 2"] {
        write(r##"{"colors": {"canvas": "#123456"}, "fonts": {"ui": "Fira Sans"}}"##);
        delivered(&hub, &woken, |hub| store(hub, "lastError").is_empty());
        write(broken);
        delivered(&hub, &woken, |hub| !store(hub, "lastError").is_empty());
        assert_eq!(store(&hub, "loaded"), "true", "{broken}");
        assert_eq!(store(&hub, "fontUi"), "Fira Sans", "{broken}");
    }
    // Fixed again: it follows the file once more.
    write(r##"{"fonts": {"ui": "Fira Mono"}}"##);
    delivered(&hub, &woken, |hub| store(hub, "fontUi") == "Fira Mono");
    assert_eq!(store(&hub, "lastError"), "");
}
