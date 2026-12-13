//! SF Symbols mapping and `ShellIcon` fallback tests.

mod common;

use std::cell::RefCell;
use std::rc::Rc;

use common::{call, compile_roots, read};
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

/// A PNG `side` pixels square in one colour: what a theme draws.
fn square_png(side: u32) -> Vec<u8> {
    let image = image::RgbaImage::from_pixel(side, side, image::Rgba([0, 0, 0, 255]));
    let mut png = std::io::Cursor::new(Vec::new());
    image
        .write_to(&mut png, image::ImageFormat::Png)
        .expect("a PNG");
    png.into_inner()
}

/// `ShellIcon` draws the platform's SF Symbol when the icon theme has it,
/// the `.fill` one for a filled icon, and the Lucide path for a name with
/// no mapping, a symbol the theme lacks, or with system symbols off. The
/// theme here stands in for macOS's: it draws `sidebar.left` and
/// `star.fill` and nothing else.
#[test]
fn shell_icon_shows_the_themes_sf_symbol_or_falls_back_to_lucide() {
    let harness = r#"
import QtQuick
import HalC2.Bricks

Item {
    id: root
    width: 160
    height: 32

    ShellIcon { objectName: "mapped"; name: "panel-left"; size: 16; preferSystemSymbols: true }
    ShellIcon { objectName: "filled"; x: 24; name: "star"; filled: true; size: 16; preferSystemSymbols: true }
    ShellIcon { objectName: "unmapped"; x: 48; name: "bot"; size: 16; preferSystemSymbols: true }
    ShellIcon { objectName: "lacking"; x: 72; name: "star"; size: 16; preferSystemSymbols: true }
    ShellIcon { objectName: "off"; x: 96; name: "panel-left"; size: 16; preferSystemSymbols: false }
    ShellIcon { objectName: "platform"; x: 120; name: "panel-left"; size: 16 }

    function child(item, name) {
        for (var i = 0; i < item.children.length; i++) {
            if (item.children[i].objectName === name)
                return item.children[i];
        }
        return null;
    }

    // What one icon shows: its SF name, whether it uses it, and which
    // of its two pictures is visible.
    function describe(iconName) {
        var icon = child(root, iconName);
        return "symbol=" + icon.systemSymbol
            + " sf=" + icon.useSystemSymbol
            + " image=" + child(icon, "sfSymbolImage").visible
            + " lucide=" + child(icon, "lucideFallback").visible;
    }

    readonly property bool platformPrefers: child(root, "platform").preferSystemSymbols
}
"#;
    let compiled = compile_with_probe("IconHarness.qml", harness);

    set_fonts(Fonts::Bundled);
    let engine = App::new("test")
        .register(hal_c2_shell::register)
        .source(compiled.source)
        .build_engine();
    let picture = Picture::new(160, 32).settle(50);
    picture.install(&engine);
    hal_c2_shell::start(
        &engine,
        &Launch::default(),
        Rc::new(Disconnected::default()),
    );
    // The theme is the engine's own, so it reaches no other test.
    let asked = Rc::new(RefCell::new(Vec::<String>::new()));
    let log = asked.clone();
    ljos_controls::set_icon_theme(&engine, move |name, side| {
        log.borrow_mut().push(name.to_owned());
        matches!(name, "sidebar.left" | "star.fill").then(|| square_png(side))
    });

    let root = engine
        .create_from_url("IconHarness", None, Vec::new())
        .expect("IconHarness is made");
    let png = picture.png(&engine, root).expect("renders icons cleanly");
    assert_eq!(&png[..8], b"\x89PNG\r\n\x1a\n");

    let describe = |name: &str| {
        engine
            .to_js_string(&call(
                &engine,
                root,
                "describe",
                &[Value::String(name.into())],
            ))
            .to_string()
    };
    let sf = |symbol: &str| format!("symbol={symbol} sf=true image=true lucide=false");
    let lucide = |symbol: &str| format!("symbol={symbol} sf=false image=false lucide=true");

    // A mapped name the theme draws is the SF Symbol.
    assert_eq!(describe("mapped"), sf("sidebar.left"));
    // A filled icon asks for, and shows, the `.fill` symbol.
    assert_eq!(describe("filled"), sf("star.fill"));
    // No mapping: Lucide, and the theme is not asked.
    assert_eq!(describe("unmapped"), lucide(""));
    // Mapped, but the theme lacks the symbol: Lucide.
    assert_eq!(describe("lacking"), lucide("star"));
    // System symbols off: Lucide, though the theme has the symbol.
    assert_eq!(describe("off"), lucide(""));

    let asked = asked.borrow();
    for name in ["sidebar.left", "star.fill", "star"] {
        assert!(asked.iter().any(|n| n == name), "{name} asked: {asked:?}");
    }
    assert!(
        asked.iter().all(|n| n.contains('.') || n == "star"),
        "only SF names are asked: {asked:?}"
    );

    // Off Apple platforms the default is Lucide whatever the theme has.
    let platform = cfg!(any(target_os = "macos", target_os = "ios"));
    assert_eq!(
        read(&engine, root, "platformPrefers"),
        Value::Bool(platform)
    );
    if !platform {
        assert_eq!(describe("platform"), lucide(""));
    }
}
