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
/// static `Component` switch so `ljos migrate` can lower it. Every section in
/// `js/settingsPages.js` must map through `SettingsHost`'s switch to its own
/// `Component` (checked both statically and by driving `SettingsHost` at
/// runtime), with no extra cases or orphan components left behind.
#[test]
fn settings_host_matches_settings_pages_js() {
    use ljos::prelude::Value;
    use std::collections::{BTreeMap, BTreeSet};

    let bricks_dir =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../packages/qml/HalC2/Bricks");
    let pages_js = std::fs::read_to_string(bricks_dir.join("js/settingsPages.js"))
        .expect("settingsPages.js is readable");
    let host_qml = std::fs::read_to_string(bricks_dir.join("SettingsHost.qml"))
        .expect("SettingsHost.qml is readable");

    let sections: Vec<(String, String)> = pages_js
        .lines()
        .filter_map(|line| {
            let to = line.split_once("to: \"")?.1.split_once('"')?.0;
            let brick = line.split_once("brick: \"")?.1.split_once('"')?.0;
            Some((to.to_owned(), brick.to_owned()))
        })
        .collect();
    assert!(
        !sections.is_empty(),
        "parsed at least one section from js/settingsPages.js"
    );
    let js_bricks: BTreeSet<String> = sections.iter().map(|(_, b)| b.clone()).collect();

    // Parse every `case "<Brick>": return <compId>;` (inline or on the next line).
    let mut case_to_id: BTreeMap<String, String> = BTreeMap::new();
    let lines: Vec<&str> = host_qml.lines().collect();
    for (i, line) in lines.iter().enumerate() {
        let trimmed = line.trim();
        let Some(after) = trimmed.strip_prefix("case \"") else {
            continue;
        };
        let (brick, rest) = after.split_once("\":").expect("case label ends with `\":`");
        let ret_line = if rest.trim().is_empty() {
            lines
                .get(i + 1)
                .map(|l| l.trim())
                .expect("case body follows case label")
        } else {
            rest.trim()
        };
        let comp_id = ret_line
            .strip_prefix("return ")
            .and_then(|s| s.strip_suffix(';').or(Some(s)))
            .map(str::trim)
            .unwrap_or_else(|| {
                panic!("case \"{brick}\" does not return a component id: {ret_line:?}")
            });
        assert!(
            case_to_id
                .insert(brick.to_owned(), comp_id.to_owned())
                .is_none(),
            "duplicate case \"{brick}\" in SettingsHost.qml"
        );
    }

    // Parse every `Component { id: <compId>; <Brick> {} }` declaration.
    let mut id_to_brick: BTreeMap<String, String> = BTreeMap::new();
    for line in &lines {
        let trimmed = line.trim();
        let Some(after_comp) = trimmed.strip_prefix("Component") else {
            continue;
        };
        let Some(body) = after_comp
            .trim()
            .strip_prefix('{')
            .and_then(|s| s.strip_suffix('}'))
        else {
            panic!("expected single-line Component declaration in SettingsHost.qml: {trimmed:?}");
        };
        let Some((id_part, inst_part)) = body.split_once(';') else {
            panic!("expected `id: <name>; <Brick> {{}}` in Component: {trimmed:?}");
        };
        let comp_id = id_part
            .trim()
            .strip_prefix("id:")
            .map(str::trim)
            .unwrap_or_else(|| panic!("missing `id:` in Component: {trimmed:?}"));
        let brick = inst_part
            .trim()
            .strip_suffix("{}")
            .map(str::trim)
            .unwrap_or_else(|| panic!("expected `<Brick> {{}}` in Component: {trimmed:?}"));
        assert!(
            id_to_brick
                .insert(comp_id.to_owned(), brick.to_owned())
                .is_none(),
            "duplicate Component id `{comp_id}` in SettingsHost.qml"
        );
    }

    let host_cases: BTreeSet<String> = case_to_id.keys().cloned().collect();
    let missing_in_host: Vec<&String> = js_bricks.difference(&host_cases).collect();
    let extra_in_host: Vec<&String> = host_cases.difference(&js_bricks).collect();
    assert!(
        missing_in_host.is_empty() && extra_in_host.is_empty(),
        "SettingsHost.qml switch and js/settingsPages.js brick list diverged:\n  missing in SettingsHost.qml: {missing_in_host:?}\n  extra in SettingsHost.qml:   {extra_in_host:?}"
    );

    let mut used_ids: BTreeSet<String> = BTreeSet::new();
    for (brick, comp_id) in &case_to_id {
        let actual_brick = id_to_brick
            .get(comp_id)
            .unwrap_or_else(|| panic!("case \"{brick}\" returns unknown Component id `{comp_id}`"));
        assert_eq!(
            actual_brick, brick,
            "case \"{brick}\" returns Component `{comp_id}` which wraps `{actual_brick}`, not `{brick}`"
        );
        used_ids.insert(comp_id.clone());
    }
    let unused_components: Vec<&String> = id_to_brick
        .keys()
        .filter(|id| !used_ids.contains(*id))
        .collect();
    assert!(
        unused_components.is_empty(),
        "SettingsHost.qml has unused Components: {unused_components:?}"
    );

    // Also drive the real `SettingsHost` brick at runtime for every section in
    // `js/settingsPages.js` and assert the loaded item's QML type matches.
    let compiled = compile_roots(&Roots::checkout());
    let engine = App::new("test")
        .register(hal_c2_shell::register)
        .source(compiled.source)
        .build_engine();
    ljos_controls::WindowSystem::of(&engine).set_host(|| {});
    let mc = Rc::new(Disconnected::default());
    hal_c2_shell::start(&engine, &Launch::default(), mc);
    let host = hal_c2_shell::bridge::Bridge::main(&engine)
        .in_scope(&engine, || {
            engine.create_from_url("HalC2/Bricks/SettingsHost", None, Vec::new())
        })
        .expect("SettingsHost instantiates");

    for (to, expected_brick) in &sections {
        engine
            .write_by_name(host, "section", Value::String(to.clone().into()))
            .unwrap_or_else(|e| panic!("setting section to {to:?} failed: {e:?}"));
        let item = engine
            .read_by_name(host, "item")
            .as_object()
            .unwrap_or_else(|| panic!("SettingsHost loaded no item for section {to:?}"));
        let actual_type = engine.warning_type_name(item, "");
        assert_eq!(
            actual_type, *expected_brick,
            "SettingsHost for section {to:?} loaded `{actual_type}`, expected `{expected_brick}`"
        );
    }
}

/// `RouteView.qml` replaces dynamic `Qt.resolvedUrl(brick + ".qml")` with a
/// static `Component` switch so `ljos migrate` can lower it. Every `brick` in
/// `js/centreViews.js` must have a matching `case` + `Component` in
/// `RouteView.qml`, and vice versa.
#[test]
fn route_view_matches_centre_views_js() {
    use std::collections::BTreeSet;

    let bricks_dir =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../packages/qml/HalC2/Bricks");
    let views_js = std::fs::read_to_string(bricks_dir.join("js/centreViews.js"))
        .expect("centreViews.js is readable");
    let route_qml = std::fs::read_to_string(bricks_dir.join("RouteView.qml"))
        .expect("RouteView.qml is readable");

    let js_bricks: BTreeSet<String> = views_js
        .lines()
        .filter_map(|line| {
            let after = line.split_once("brick: \"")?.1;
            let name = after.split_once('"')?.0;
            Some(name.to_owned())
        })
        .collect();
    assert!(
        !js_bricks.is_empty(),
        "parsed at least one brick from js/centreViews.js"
    );

    let route_cases: BTreeSet<String> = route_qml
        .lines()
        .filter_map(|line| {
            let trimmed = line.trim();
            let after = trimmed.strip_prefix("case \"")?;
            let name = after.split_once("\":")?.0;
            Some(name.to_owned())
        })
        .collect();

    let missing_in_route: Vec<&String> = js_bricks.difference(&route_cases).collect();
    let extra_in_route: Vec<&String> = route_cases.difference(&js_bricks).collect();
    assert!(
        missing_in_route.is_empty() && extra_in_route.is_empty(),
        "RouteView.qml switch and js/centreViews.js brick list diverged:\n  missing in RouteView.qml: {missing_in_route:?}\n  extra in RouteView.qml:   {extra_in_route:?}"
    );

    for brick in &js_bricks {
        let needle = format!("{brick} {{}}");
        assert!(
            route_qml.contains(&needle),
            "RouteView.qml is missing a Component instantiating `{needle}`"
        );
    }
}
