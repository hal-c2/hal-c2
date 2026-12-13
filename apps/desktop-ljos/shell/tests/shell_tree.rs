//! `HalC2.Shell` as one module of native and QML types, the real bricks
//! loading under DefaultShell, and the code build.rs compiled from them.

mod common;

use std::path::Path;
use std::rc::Rc;

use common::{compile_roots, shell_with, text};
use hal_c2_shell::Launch;
use hal_c2_shell::mc::Disconnected;
use hal_c2_shell::qml::Roots;
use ljos::dev::Severity;
use ljos::render::{Fonts, Picture, set_fonts};
use ljos::{App, ComponentSource as _};

#[test]
fn native_and_qml_singletons_share_the_module() {
    let files = [
        (
            "HalC2/Shell/Palette",
            "pragma Singleton\nimport QtQuick\nimport HalC2.Shell\nQtObject { readonly property string kind: Shell.state.route.kind }\n",
        ),
        (
            "Main",
            "import QtQuick\nimport HalC2.Shell\nItem { readonly property string seen: Palette.kind + \"/\" + Runtime.appVersion }\n",
        ),
    ];
    let qmldirs = [(
        "HalC2/Shell",
        "module HalC2.Shell\nsingleton Palette 1.0 Palette.qml\n",
    )];
    let (engine, root) = shell_with(&files, &qmldirs, Rc::new(Disconnected::default()));
    let seen = text(&engine, root, "seen");
    assert_eq!(seen, format!("home/{}", hal_c2_shell::APP_VERSION));
}

#[test]
fn the_desktop_shell_loads_from_the_checkout() {
    let compiled = compile_roots(&Roots::checkout());
    let errors: Vec<String> = compiled
        .diagnostics
        .iter()
        .filter(|d| d.severity == Severity::Error)
        .map(ToString::to_string)
        .collect();
    assert!(
        errors.is_empty(),
        "every QML file compiles:\n{}",
        errors.join("\n")
    );
    let source = compiled.source;
    let shell_window = source.url("HalC2/Bricks/ShellWindow");
    set_fonts(Fonts::Bundled);
    let engine = App::new("test")
        .register(hal_c2_shell::register)
        .source(source)
        .build_engine();
    // As the app's shell: the shell's `Window` gets a window of its own,
    // where its popups find their overlay.
    ljos_controls::WindowSystem::of(&engine).set_host(|| {});
    let picture = Picture::new(640, 400).settle(200);
    picture.install(&engine);
    let mc = Rc::new(Disconnected::default());
    hal_c2_shell::start(&engine, &Launch::default(), mc.clone());
    hal_c2_shell::bridge::Bridge::of(&engine).dispatch(
        &engine,
        "usage.open",
        serde_json::Value::Null,
    );
    let loader = hal_c2_shell::bridge::Bridge::main(&engine)
        .in_scope(&engine, || engine.create_from_url("Main", None, Vec::new()))
        .expect("Main is made");
    // Main is the loader; the built-in shell is the `Window` it shows.
    let root = engine
        .read_by_name(loader, "item")
        .as_object()
        .expect("the built-in shell is shown");
    mc.deliver(&engine);
    let png = picture.png(&engine, root).expect("a picture");
    assert_eq!(&png[..8], b"\x89PNG\r\n\x1a\n");
    // The bricks run the code build.rs compiled from them, which agrees
    // with the dynamic tiers (the cross-check is on in a debug build).
    assert_eq!(engine.aot_file(&shell_window), Some(true));
    let stats = engine.aot_stats();
    assert!(stats.runs > 0, "{stats:?}");
    let differ: Vec<String> = engine
        .take_warnings()
        .into_iter()
        .filter(|w| w.contains("compiled code") && !same_value(w))
        .collect();
    assert!(differ.is_empty(), "{stats:?}\n{}", differ.join("\n"));
}

/// The ljostypes.json build.rs compiles against says what `register`
/// registers. `LJOS_TYPES=write cargo test -p hal_c2_shell --test shell_tree`
/// writes it.
#[test]
fn the_type_dump_file_is_current() {
    let file = Path::new(env!("CARGO_MANIFEST_DIR")).join("ljostypes.json");
    ljos::types::check_file(&file, hal_c2_shell::register).unwrap_or_else(|e| panic!("{e}"));
}

/// Whether a cross-check warning gives the same value for both sides: one
/// that differs only in what was read. Compiled code does not track a read
/// of a readonly constant, which the dynamic tiers do, and the check counts
/// that as a mismatch; the binding is right, as the constant cannot change.
fn same_value(warning: &str) -> bool {
    warning
        .split_once("compiled gave ")
        .and_then(|(_, rest)| rest.split_once("; dynamic gave "))
        .is_some_and(|(compiled, dynamic)| dynamic.starts_with(&format!("{compiled};")))
}

/// `SettingsHost.qml` replaces dynamic `Qt.resolvedUrl(brick + ".qml")` with a
/// static `Component` switch so `ljos migrate` can lower it. Every `brick` in
/// `js/settingsPages.js` must have a matching `case` + `Component` in
/// `SettingsHost.qml`, and vice versa.
#[test]
fn settings_host_matches_settings_pages_js() {
    use std::collections::BTreeSet;

    let bricks_dir = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../packages/qml/HalC2/Bricks");
    let pages_js = std::fs::read_to_string(bricks_dir.join("js/settingsPages.js"))
        .expect("settingsPages.js is readable");
    let host_qml = std::fs::read_to_string(bricks_dir.join("SettingsHost.qml"))
        .expect("SettingsHost.qml is readable");

    let js_bricks: BTreeSet<String> = pages_js
        .lines()
        .filter_map(|line| {
            let after = line.split_once("brick: \"")?.1;
            let name = after.split_once('"')?.0;
            Some(name.to_owned())
        })
        .collect();
    assert!(
        !js_bricks.is_empty(),
        "parsed at least one brick from js/settingsPages.js"
    );

    let host_cases: BTreeSet<String> = host_qml
        .lines()
        .filter_map(|line| {
            let trimmed = line.trim();
            let after = trimmed.strip_prefix("case \"")?;
            let name = after.split_once("\":")?.0;
            Some(name.to_owned())
        })
        .collect();

    let missing_in_host: Vec<&String> = js_bricks.difference(&host_cases).collect();
    let extra_in_host: Vec<&String> = host_cases.difference(&js_bricks).collect();
    assert!(
        missing_in_host.is_empty() && extra_in_host.is_empty(),
        "SettingsHost.qml switch and js/settingsPages.js brick list diverged:\n  missing in SettingsHost.qml: {missing_in_host:?}\n  extra in SettingsHost.qml:   {extra_in_host:?}"
    );

    for brick in &js_bricks {
        let needle = format!("{brick} {{}}");
        assert!(
            host_qml.contains(&needle),
            "SettingsHost.qml is missing a Component instantiating `{needle}`"
        );
    }
}
