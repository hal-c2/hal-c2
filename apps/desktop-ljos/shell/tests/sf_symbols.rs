//! SF Symbols mapping and `ShellIcon` fallback tests.

mod common;

use std::rc::Rc;

use common::{compile_roots, read, text};
use hal_c2_shell::Launch;
use hal_c2_shell::mc::Disconnected;
use hal_c2_shell::qml::Roots;
use ljos::App;
use ljos::dev::{Compiled, Severity};
use ljos::prelude::Value;
use ljos::render::{Fonts, Picture, set_fonts};

/// Compiles the checkout QML roots together with one extra probe component.
fn compile_with_probe(filename: &str, source: &str) -> Compiled {
    let dir = tempfile::tempdir().expect("a directory for the probe");
    std::fs::write(dir.path().join(filename), source).expect("write probe QML");
    let mut dirs = Roots::checkout().dirs().expect("the roots are there");
    dirs.push(dir.path().to_path_buf());
    let snapshot = ljos::engine();
    hal_c2_shell::register(&snapshot);
    let paths: Vec<&std::path::Path> = dirs.iter().map(|p| p.as_path()).collect();
    let compiled = ljos::dev::compile_quiet(&paths, Some(&snapshot)).expect("the bricks compile");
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
    compiled
}

fn strip_pragma_library(src: &str) -> String {
    src.lines()
        .filter(|line| line.trim() != ".pragma library")
        .collect::<Vec<_>>()
        .join("\n")
}

/// Every Lucide icon mapped in `sfSymbols.js` (regular and filled) must have
/// a non-empty Lucide fallback in `lucide.js`, and every SF Symbol name must
/// be a valid dot-separated identifier.
#[test]
fn every_mapped_sf_symbol_has_a_lucide_fallback() {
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

    let bricks = Roots::checkout().bricks;
    let lucide_js = strip_pragma_library(
        &std::fs::read_to_string(bricks.join("HalC2/Bricks/js/lucide.js")).expect("read lucide.js"),
    );
    let sf_js = strip_pragma_library(
        &std::fs::read_to_string(bricks.join("HalC2/Bricks/js/sfSymbols.js"))
            .expect("read sfSymbols.js"),
    );

    let engine = App::new("test")
        .register(hal_c2_shell::register)
        .source(compiled.source)
        .build_engine();
    let script = format!(
        r#"(function() {{
    const Lucide = (function() {{
        {lucide_js}
        return {{ paths, path }};
    }})();
    const SfSymbols = (function() {{
        {sf_js}
        return {{ symbols, filledSymbols, symbol }};
    }})();

    const issues = [];
    const regularKeys = Object.keys(SfSymbols.symbols);
    if (regularKeys.length === 0) {{
        issues.push("symbols table is empty");
    }}
    const sfPattern = /^[a-z0-9]+(\.[a-z0-9]+)*$/;
    for (let i = 0; i < regularKeys.length; i++) {{
        const k = regularKeys[i];
        const sf = SfSymbols.symbol(k, false);
        if (!sf || !sfPattern.test(sf)) {{
            issues.push("invalid sf symbol for " + k + ": " + sf);
        }}
        if (!Lucide.path(k)) {{
            issues.push("missing lucide fallback for symbol: " + k);
        }}
    }}
    const filledKeys = Object.keys(SfSymbols.filledSymbols);
    if (filledKeys.length === 0) {{
        issues.push("filledSymbols table is empty");
    }}
    for (let j = 0; j < filledKeys.length; j++) {{
        const fk = filledKeys[j];
        const fsf = SfSymbols.symbol(fk, true);
        if (!fsf || !sfPattern.test(fsf) || !fsf.endsWith(".fill")) {{
            issues.push("invalid filled sf symbol for " + fk + ": " + fsf);
        }}
        if (!Lucide.path(fk)) {{
            issues.push("missing lucide fallback for filled symbol: " + fk);
        }}
        if (!SfSymbols.symbols[fk]) {{
            issues.push("filled symbol missing regular entry: " + fk);
        }}
    }}
    if (SfSymbols.symbol("bot", false) !== "") {{
        issues.push("expected unmapped icon 'bot' to return empty string");
    }}
    if (SfSymbols.symbol("no-such-icon", false) !== "") {{
        issues.push("expected unknown icon to return empty string");
    }}
    if (SfSymbols.symbol("panel-left", false) !== "sidebar.left") {{
        issues.push("expected panel-left -> sidebar.left");
    }}
    if (SfSymbols.symbol("panel-left", true) !== "") {{
        issues.push("expected panel-left (filled) to fall back to empty string");
    }}
    if (SfSymbols.symbol("star", true) !== "star.fill") {{
        issues.push("expected star (filled) -> star.fill");
    }}
    return JSON.stringify({{
        regularCount: regularKeys.length,
        filledCount: filledKeys.length,
        issues: issues
    }});
}})()"#
    );
    let raw = engine
        .eval_js(&script)
        .expect("mapping check script succeeds")
        .to_js_string();
    let parsed: serde_json::Value =
        serde_json::from_str(&raw).unwrap_or_else(|e| panic!("invalid JSON {raw}: {e}"));
    let issues = parsed["issues"].as_array().expect("issues array");
    assert!(issues.is_empty(), "mapping table issues: {issues:?}");
    let regular_count = parsed["regularCount"].as_u64().unwrap_or(0);
    let filled_count = parsed["filledCount"].as_u64().unwrap_or(0);
    assert!(
        regular_count >= 100,
        "expected >= 100 mapped icons, got {regular_count}"
    );
    assert!(
        filled_count >= 50,
        "expected >= 50 filled icons, got {filled_count}"
    );
}

/// `ShellIcon` uses Lucide off-Mac, resolves SF Symbol names when system
/// symbols are enabled, and keeps Lucide visible whenever the platform icon
/// theme does not supply the symbol.
#[test]
fn shell_icon_uses_lucide_fallback_when_system_symbol_is_unavailable() {
    let harness = r#"
import QtQuick
import HalC2.Bricks

Item {
    id: root
    width: 120
    height: 32

    ShellIcon {
        id: offMac
        objectName: "offMac"
        name: "panel-left"
        size: 16
    }

    ShellIcon {
        id: macMapped
        objectName: "macMapped"
        x: 24
        name: "panel-left"
        size: 16
        preferSystemSymbols: true
    }

    ShellIcon {
        id: macFilled
        objectName: "macFilled"
        x: 48
        name: "star"
        size: 16
        filled: true
        preferSystemSymbols: true
    }

    ShellIcon {
        id: macUnmapped
        objectName: "macUnmapped"
        x: 72
        name: "bot"
        size: 16
        preferSystemSymbols: true
    }

    readonly property bool offMacPrefers: offMac.preferSystemSymbols
    readonly property string offMacSymbol: offMac.systemSymbol
    readonly property bool offMacUsesSf: offMac.useSystemSymbol

    readonly property string macMappedSymbol: macMapped.systemSymbol
    readonly property bool macMappedUsesSf: macMapped.useSystemSymbol

    readonly property string macFilledSymbol: macFilled.systemSymbol
    readonly property bool macFilledUsesSf: macFilled.useSystemSymbol

    readonly property string macUnmappedSymbol: macUnmapped.systemSymbol
    readonly property bool macUnmappedUsesSf: macUnmapped.useSystemSymbol

    function findChild(parentItem, targetName) {
        for (var i = 0; i < parentItem.children.length; i++) {
            if (parentItem.children[i].objectName === targetName) {
                return parentItem.children[i];
            }
        }
        return null;
    }

    readonly property bool offMacFallbackVisible: findChild(offMac, "lucideFallback").visible
    readonly property bool macMappedFallbackVisible: findChild(macMapped, "lucideFallback").visible
    readonly property bool macMappedSfVisible: findChild(macMapped, "sfSymbolImage").visible
    readonly property string macMappedSfName: findChild(macMapped, "sfSymbolImage").name
}
"#;
    let compiled = compile_with_probe("IconHarness.qml", harness);

    set_fonts(Fonts::Bundled);
    let engine = App::new("test")
        .register(hal_c2_shell::register)
        .source(compiled.source)
        .build_engine();
    let picture = Picture::new(120, 32).settle(50);
    picture.install(&engine);
    hal_c2_shell::start(
        &engine,
        &Launch::default(),
        Rc::new(Disconnected::default()),
    );

    let root = engine
        .create_from_url("IconHarness", None, Vec::new())
        .expect("IconHarness is made");

    #[cfg(not(any(target_os = "macos", target_os = "ios")))]
    {
        assert_eq!(read(&engine, root, "offMacPrefers"), Value::Bool(false));
        assert_eq!(text(&engine, root, "offMacSymbol"), "");
        assert_eq!(read(&engine, root, "offMacUsesSf"), Value::Bool(false));
        assert_eq!(
            read(&engine, root, "offMacFallbackVisible"),
            Value::Bool(true)
        );
    }

    assert_eq!(text(&engine, root, "macMappedSymbol"), "sidebar.left");
    assert_eq!(text(&engine, root, "macMappedSfName"), "sidebar.left");
    assert_eq!(text(&engine, root, "macFilledSymbol"), "star.fill");
    assert_eq!(text(&engine, root, "macUnmappedSymbol"), "");

    // Headless test has no AppKit SF Symbol theme installed, so every icon
    // cleanly falls back to the Lucide Shape.
    assert_eq!(read(&engine, root, "macMappedUsesSf"), Value::Bool(false));
    assert_eq!(read(&engine, root, "macFilledUsesSf"), Value::Bool(false));
    assert_eq!(read(&engine, root, "macUnmappedUsesSf"), Value::Bool(false));
    assert_eq!(
        read(&engine, root, "macMappedFallbackVisible"),
        Value::Bool(true)
    );
    assert_eq!(
        read(&engine, root, "macMappedSfVisible"),
        Value::Bool(false)
    );

    let png = picture.png(&engine, root).expect("renders icons cleanly");
    assert_eq!(&png[..8], b"\x89PNG\r\n\x1a\n");
}
