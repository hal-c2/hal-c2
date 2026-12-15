//! A brick of packages/qml/HalC2/Bricks shown over the scenario's shell, as
//! desktop-qt's Brick (features/Brick.h): its singletons (Shell, Theme,
//! the controllers') are the world's, because it is made in the world's
//! engine and shown in the world's window. Steps drive it as the user
//! would, with the pointer and keys on that window, and read back what it
//! shows.
//!
//! A brick's document (`import QtQuick\nimport HalC2.Bricks\nHomePage {}`)
//! is compiled with the checkout's QML roots once per process and document,
//! inside a probe that knows how to find its items, popups included.

use std::cell::RefCell;
use std::collections::HashMap;

use ljos::MapSource;
use ljos::item::{KeyEvent, Modifiers, key};
use ljos::prelude::{ObjectId, Value};

use crate::harness::{Failure, Outcome};
use crate::world::World;
use crate::{expect, fail};

/// What wraps a brick's document: its root at `size`, and the functions
/// the steps reach its items through (an item's popup is the overlay's,
/// beside the brick, as in Qt).
const PROBE: &str = r#"
Item {
    id: brickProbe
    width: %W%
    height: %H%
    readonly property Item brickRoot: children.length > 0 ? children[0] : null
    function brickTrees() {
        var trees = [brickProbe]
        var overlay = brickProbe.Overlay.overlay
        if (overlay) trees.push(overlay)
        return trees
    }
    function brickFindIn(item, name) {
        if (!item) return null
        if (item.objectName === name) return item
        // data, not children: a closed Popup is no visual child, as
        // findChild finds it in Qt.
        var kids = item.data || item.children || []
        for (var i = 0; i < kids.length; i++) {
            var found = brickFindIn(kids[i], name)
            if (found) return found
        }
        // What an item holds that is not an item: a popup is declared
        // among its data, beside its children.
        var held = item.data || []
        for (var j = 0; j < held.length; j++) {
            if (kids.indexOf(held[j]) >= 0) continue
            var inside = brickFindIn(held[j], name)
            if (inside) return inside
        }
        // A control or popup keeps what is declared in it in contentData.
        var content = item.contentData || []
        for (var k = 0; k < content.length; k++) {
            if (kids.indexOf(content[k]) >= 0 || held.indexOf(content[k]) >= 0) continue
            var within = brickFindIn(content[k], name)
            if (within) return within
        }
        return null
    }
    function brickFind(name) {
        var trees = brickTrees()
        for (var i = 0; i < trees.length; i++) {
            var found = brickFindIn(trees[i], name)
            if (found) return found
        }
        return null
    }
    function brickFindVisibleIn(item, name) {
        if (!item || !item.visible) return null
        if (item.objectName === name) return item
        var kids = item.children || []
        for (var i = 0; i < kids.length; i++) {
            var found = brickFindVisibleIn(kids[i], name)
            if (found) return found
        }
        return null
    }
    function brickFindVisible(name) {
        var trees = brickTrees()
        for (var i = 0; i < trees.length; i++) {
            var found = brickFindVisibleIn(trees[i], name)
            if (found) return found
        }
        return null
    }
    function brickFindAllVisibleIn(item, name, out) {
        if (!item || !item.visible) return
        if (item.objectName === name) out.push(item)
        var kids = item.children || []
        for (var i = 0; i < kids.length; i++) brickFindAllVisibleIn(kids[i], name, out)
    }
    function brickFindVisibleNth(name, n) {
        var out = []
        var trees = brickTrees()
        for (var i = 0; i < trees.length; i++) brickFindAllVisibleIn(trees[i], name, out)
        return n < out.length ? out[n] : null
    }
    function brickShowsIn(item, text) {
        if (!item || !item.visible) return false
        if (item.text !== undefined && String(item.text) === text) return true
        var kids = item.children || []
        for (var i = 0; i < kids.length; i++) {
            if (brickShowsIn(kids[i], text)) return true
        }
        // A menu declared in a control keeps its entries in contentData.
        var content = item.contentData || []
        for (var j = 0; j < content.length; j++) {
            if (kids.indexOf(content[j]) >= 0) continue
            if (brickShowsIn(content[j], text)) return true
        }
        return false
    }
    function brickShows(text) {
        var trees = brickTrees()
        for (var i = 0; i < trees.length; i++) {
            if (brickShowsIn(trees[i], text)) return true
        }
        return false
    }
    function brickHolds(item, text) {
        if (!item) return false
        if (item.text !== undefined && String(item.text) === text) return true
        var kids = item.children || []
        for (var i = 0; i < kids.length; i++) {
            if (brickHolds(kids[i], text)) return true
        }
        return false
    }
    function brickFindHoldingIn(item, name, text) {
        if (!item) return null
        if (item.objectName === name && brickHolds(item, text)) return item
        var kids = item.children || []
        for (var i = 0; i < kids.length; i++) {
            var found = brickFindHoldingIn(kids[i], name, text)
            if (found) return found
        }
        return null
    }
    function brickFindHolding(name, text) {
        var trees = brickTrees()
        for (var i = 0; i < trees.length; i++) {
            var found = brickFindHoldingIn(trees[i], name, text)
            if (found) return found
        }
        return null
    }
    function brickVisibleIn(item, name) {
        if (!item || !item.visible) return null
        if (item.objectName === name) return item
        var kids = item.children || []
        for (var i = 0; i < kids.length; i++) {
            var found = brickVisibleIn(kids[i], name)
            if (found) return found
        }
        return null
    }
    function brickVisibleBeside(item, name) {
        return brickVisibleIn(item.parent, name)
    }
    function brickAt(item, fx, fy) {
        return item.mapToItem(null, item.width * fx, item.height * fy)
    }
    // The point, in window coordinates, a little inside where the first of
    // the texts named `name` under `item` that `pattern` matches has the
    // match; else the texts seen, as a string.
    function brickTextPoint(item, name, pattern) {
        var pending = [item]
        var seen = []
        var expression = new RegExp(pattern)
        while (pending.length > 0) {
            var next = pending.shift()
            var kids = next.children || []
            for (var i = 0; i < kids.length; i++) pending.push(kids[i])
            if (next.objectName !== name) continue
            var drawn = next.getText(0, next.length)
            seen.push(drawn)
            var found = expression.exec(drawn)
            if (!found) continue
            var place = next.positionToRectangle(found.index)
            return next.mapToItem(null, place.x + 4, place.y + place.height / 2)
        }
        return seen.join(" | ")
    }
    function brickAtPx(item, x, y) {
        return item.mapToItem(null, x, y)
    }
    function brickTopIndex(view) {
        return view.indexAt(view.contentX, view.contentY + 1)
    }
    function brickTreeNodeIn(item, path) {
        if (!item) return null
        if (item.objectName === "diffTreeNode" && item.modelData && item.modelData.path === path) return item
        var kids = item.children || []
        for (var i = 0; i < kids.length; i++) {
            var found = brickTreeNodeIn(kids[i], path)
            if (found) return found
        }
        return null
    }
    function brickTreeNode(path) {
        return brickTreeNodeIn(brickProbe, path)
    }
    function brickLineCommentIn(item, file, line) {
        if (!item) return null
        if (item.objectName === "diffLineComment" && item.row && item.row.newLine === line
            && item.row.sign === "+" && item.row.file === file) return item
        var kids = item.children || []
        for (var i = 0; i < kids.length; i++) {
            var found = brickLineCommentIn(kids[i], file, line)
            if (found) return found
        }
        return null
    }
    function brickLineComment(file, line) {
        return brickLineCommentIn(brickProbe, file, line)
    }
    function brickFocusedIn(item, prefix) {
        if (!item) return false
        if (item.activeFocus && String(item.objectName || "").indexOf(prefix) === 0) return true
        var kids = item.data || item.children || []
        for (var i = 0; i < kids.length; i++) {
            if (brickFocusedIn(kids[i], prefix)) return true
        }
        var content = item.contentData || []
        for (var j = 0; j < content.length; j++) {
            if (kids.indexOf(content[j]) >= 0) continue
            if (brickFocusedIn(content[j], prefix)) return true
        }
        return false
    }
    function brickFocused(prefix) {
        var trees = brickTrees()
        for (var i = 0; i < trees.length; i++) {
            if (brickFocusedIn(trees[i], prefix)) return true
        }
        return false
    }
%BODY%
}
"#;

thread_local! {
    /// Each document's compiled roots and probe, packed, by its text and
    /// size: a `MapSource` is used up by the root it makes.
    static COMPILED: RefCell<HashMap<String, Vec<u8>>> = RefCell::new(HashMap::new());
}

/// The probe for `qml` at `width` by `height`: its imports first, then
/// the document's root inside the probe item.
fn probe_source(qml: &str, width: f64, height: f64) -> String {
    let (imports, body): (Vec<&str>, Vec<&str>) = qml
        .lines()
        .partition(|line| line.trim_start().starts_with("import "));
    let mut source = imports.join("\n");
    source.push_str("\nimport QtQuick\nimport QtQuick.Controls\n");
    source.push_str(
        &PROBE
            .replace("%W%", &width.to_string())
            .replace("%H%", &height.to_string())
            .replace("%BODY%", &body.join("\n")),
    );
    source
}

/// `files` are extra sources (name, text) compiled beside the probe, for a
/// document that uses a component made of them.
fn compile(qml: &str, files: &[(&str, &str)], width: f64, height: f64) -> Outcome<MapSource> {
    let mut key = format!("{width}x{height}\n{qml}");
    for (name, text) in files {
        key.push_str(&format!("\n{name}\n{text}"));
    }
    let unpack = |pack: &[u8]| {
        MapSource::from_pack(pack).map_err(|e| Failure(format!("the brick's pack: {e:?}")))
    };
    if let Some(pack) = COMPILED.with(|c| c.borrow().get(&key).cloned()) {
        return unpack(&pack);
    }
    let dir = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR"))
        .map_err(|e| Failure(format!("a directory for the brick: {e}")))?;
    std::fs::write(
        dir.path().join("BrickProbe.qml"),
        probe_source(qml, width, height),
    )
    .map_err(|e| Failure(format!("the brick's probe: {e}")))?;
    for (name, text) in files {
        std::fs::write(dir.path().join(name), text)
            .map_err(|e| Failure(format!("the brick's file {name}: {e}")))?;
    }
    let mut dirs = hal_c2_shell::qml::Roots::checkout()
        .dirs()
        .map_err(Failure)?;
    dirs.push(dir.path().to_path_buf());
    let snapshot = ljos::engine();
    hal_c2_shell::register(&snapshot);
    let paths: Vec<&std::path::Path> = dirs.iter().map(|p| p.as_path()).collect();
    let compiled =
        ljos::dev::compile_quiet(&paths, Some(&snapshot)).map_err(|e| Failure(e.to_string()))?;
    let errors: Vec<String> = compiled
        .diagnostics
        .iter()
        .filter(|d| d.key == "BrickProbe" && matches!(d.severity, ljos::dev::Severity::Error))
        .map(|d| format!("{}:{}: {}", d.line, d.column, d.message))
        .collect();
    expect!(
        errors.is_empty(),
        "the brick does not compile: {}",
        errors.join("; ")
    );
    let pack = compiled
        .source
        .to_pack()
        .map_err(|e| Failure(format!("the brick's pack: {e:?}")))?;
    COMPILED.with(|c| c.borrow_mut().insert(key, pack.clone()));
    unpack(&pack)
}

/// A brick shown in the world's window. A brick that outlives a step lives
/// in the world's part `Shown`, which the next brick replaces.
#[derive(Clone, Copy)]
pub struct Brick {
    /// The probe the document was shown in, or, for a brick `over` an
    /// item already on screen, that item.
    probe: ObjectId,
    /// A brick found in the app's own screen (`Brick::over`), not shown in
    /// a probe: its items are looked up from Rust.
    over: bool,
    /// The scenario's key presses ("the user presses Escape") go to this
    /// brick's window, to whatever has its keyboard focus.
    pub takes_keys: bool,
}

/// The brick the world shows, for steps that come back to it.
#[derive(Default)]
pub struct Shown(pub Option<Brick>);

impl Brick {
    /// `qml` is a document importing HalC2.Bricks, whose root is laid out
    /// at `width` by `height`.
    pub fn new(world: &mut World, qml: &str, width: f64, height: f64) -> Outcome<Brick> {
        Brick::with_files(world, qml, &[], width, height)
    }

    /// As [`Brick::new`], with `files` (name, text) compiled beside the
    /// document, which may use the components they define.
    pub fn with_files(
        world: &mut World,
        qml: &str,
        files: &[(&str, &str)],
        width: f64,
        height: f64,
    ) -> Outcome<Brick> {
        let source = compile(qml, files, width, height)?;
        let probe = world.show_root(source, "BrickProbe")?;
        let brick = Brick {
            probe,
            over: false,
            takes_keys: false,
        };
        let Some(root) = brick.root(world) else {
            fail!("the brick did not load: {qml}");
        };
        // desktop-qt's Brick sizes its root to the brick, as a Loader or an
        // anchored host sizes a page in the app.
        brick.write(world, root, "width", Value::from(width))?;
        brick.write(world, root, "height", Value::from(height))?;
        // desktop-qt's window takes the brick's size, so a point far down a
        // tall page is in it.
        world.resize(width, height)?;
        Ok(brick)
    }

    /// Shows `qml` and keeps it as the world's brick.
    pub fn show(world: &mut World, qml: &str, width: f64, height: f64) -> Outcome {
        let brick = Brick::new(world, qml, width, height)?;
        world.part::<Shown>().0 = Some(brick);
        Ok(())
    }

    /// The brick the app itself shows at `item` (a surface's own screen
    /// holding the brick, as the phone's thread holds its FilesPanel), in
    /// its place and at its size: nothing replaces the window's content.
    pub fn over(item: ObjectId) -> Brick {
        Brick {
            probe: item,
            over: true,
            takes_keys: false,
        }
    }

    /// The document's root item.
    pub fn root(&self, world: &World) -> Option<ObjectId> {
        if self.over {
            return world.engine().is_alive(self.probe).then_some(self.probe);
        }
        match world.engine().read_by_name(self.probe, "brickRoot") {
            Value::Object(root) => Some(root),
            _ => None,
        }
    }

    fn call(&self, world: &World, function: &str, args: &[Value]) -> Outcome<Value> {
        if self.over {
            return over::call(world, self.probe, function, args);
        }
        world
            .engine()
            .invoke_by_name(self.probe, function, args)
            .map_err(|e| Failure(format!("{function}: {e:?}")))
    }

    /// The item named `object_name`, popups included.
    pub fn find(&self, world: &World, object_name: &str) -> Outcome<Option<ObjectId>> {
        Ok(
            match self.call(world, "brickFind", &[Value::from(object_name)])? {
                Value::Object(item) => Some(item),
                _ => None,
            },
        )
    }

    /// The first visible item named `object_name` (several delegates may share
    /// a name and only some show), popups included.
    pub fn find_visible(&self, world: &World, object_name: &str) -> Outcome<Option<ObjectId>> {
        Ok(
            match self.call(world, "brickFindVisible", &[Value::from(object_name)])? {
                Value::Object(item) => Some(item),
                _ => None,
            },
        )
    }

    /// The item named `object_name` at or under `root`, if any.
    pub fn find_under(
        &self,
        world: &World,
        root: ObjectId,
        object_name: &str,
    ) -> Outcome<Option<ObjectId>> {
        let found = self.call(
            world,
            "brickFindIn",
            &[Value::Object(root), Value::from(object_name)],
        )?;
        Ok(match found {
            Value::Object(item) => Some(item),
            _ => None,
        })
    }

    /// Whether keyboard focus sits on an item whose name starts with
    /// `prefix` (the window's active focus item, searched in the trees).
    pub fn focused_named(&self, world: &World, prefix: &str) -> Outcome<bool> {
        Ok(matches!(
            self.call(world, "brickFocused", &[Value::from(prefix)])?,
            Value::Bool(true)
        ))
    }

    /// Whether `item`, or a visible item under it, shows `text`.
    pub fn shows_under(&self, world: &World, item: ObjectId, text: &str) -> Outcome<bool> {
        Ok(matches!(
            self.call(
                world,
                "brickShowsIn",
                &[Value::Object(item), Value::from(text)]
            )?,
            Value::Bool(true)
        ))
    }

    /// The item named `object_name` (fails the step when there is none).
    pub fn item(&self, world: &World, object_name: &str) -> Outcome<ObjectId> {
        match self.find(world, object_name)? {
            Some(item) => Ok(item),
            None => fail!("the brick has no {object_name}"),
        }
    }

    /// The item named `object_name` that has a Text or Label showing `text`
    /// somewhere inside it.
    pub fn find_holding(
        &self,
        world: &World,
        object_name: &str,
        text: &str,
    ) -> Outcome<Option<ObjectId>> {
        Ok(
            match self.call(
                world,
                "brickFindHolding",
                &[Value::from(object_name), Value::from(text)],
            )? {
                Value::Object(item) => Some(item),
                _ => None,
            },
        )
    }

    /// The visible item named `object_name` within `item`'s parent: the
    /// actions that show beside a row while the pointer is over it.
    pub fn visible_beside(
        &self,
        world: &World,
        item: ObjectId,
        object_name: &str,
    ) -> Outcome<Option<ObjectId>> {
        Ok(
            match self.call(
                world,
                "brickVisibleBeside",
                &[Value::Object(item), Value::from(object_name)],
            )? {
                Value::Object(found) => Some(found),
                _ => None,
            },
        )
    }

    /// The visible item named `object_name` at or under `item`, looking
    /// only through visible items.
    pub fn visible_in(
        &self,
        world: &World,
        item: ObjectId,
        object_name: &str,
    ) -> Outcome<Option<ObjectId>> {
        Ok(
            match self.call(
                world,
                "brickVisibleIn",
                &[Value::Object(item), Value::from(object_name)],
            )? {
                Value::Object(found) => Some(found),
                _ => None,
            },
        )
    }

    /// The Diff panel's tree entry of `path`, if the tree draws it.
    pub fn tree_node(&self, world: &World, path: &str) -> Outcome<Option<ObjectId>> {
        Ok(
            match self.call(world, "brickTreeNode", &[Value::from(path)])? {
                Value::Object(item) => Some(item),
                _ => None,
            },
        )
    }

    /// The comment button of the added line `line` of file `file` (its
    /// index in the diff), if the list has drawn that line.
    pub fn line_comment(&self, world: &World, file: usize, line: i32) -> Outcome<Option<ObjectId>> {
        Ok(
            match self.call(
                world,
                "brickLineComment",
                &[Value::from(file as i32), Value::from(line)],
            )? {
                Value::Object(item) => Some(item),
                _ => None,
            },
        )
    }

    /// The index of the row at the top of the list `view`.
    pub fn top_index(&self, world: &World, view: ObjectId) -> Outcome<i32> {
        let value = self.call(world, "brickTopIndex", &[Value::Object(view)])?;
        let engine = world.engine();
        match engine.to_js_string(&value).to_string().parse::<f64>() {
            Ok(index) => Ok(index as i32),
            Err(_) => fail!("the list has no top row: {value:?}"),
        }
    }

    /// The point (x, y), in `item`'s own pixels, in window coordinates.
    pub fn at_px(&self, world: &World, item: ObjectId, x: f64, y: f64) -> Outcome<(f64, f64)> {
        match self.call(
            world,
            "brickAtPx",
            &[Value::Object(item), Value::from(x), Value::from(y)],
        )? {
            Value::Point(p) => Ok((p.x, p.y)),
            other => fail!("no point for the item: {other:?}"),
        }
    }

    /// `item`'s point at (fx, fy) of its size, in window coordinates.
    pub fn at(&self, world: &World, item: ObjectId, fx: f64, fy: f64) -> Outcome<(f64, f64)> {
        match self.call(
            world,
            "brickAt",
            &[Value::Object(item), Value::from(fx), Value::from(fy)],
        )? {
            Value::Point(p) => Ok((p.x, p.y)),
            other => fail!("no point for the item: {other:?}"),
        }
    }

    pub fn read(&self, world: &World, item: ObjectId, name: &str) -> Value {
        world.engine().read_by_name(item, name)
    }

    /// Sets `item`'s property `name`, as the user typing into it or a test's
    /// `setProperty` would.
    pub fn write(&self, world: &mut World, item: ObjectId, name: &str, value: Value) -> Outcome {
        world
            .engine()
            .write_by_name(item, name, value)
            .map_err(|e| Failure(format!("{name} cannot be set: {e:?}")))?;
        world.pump()
    }

    pub fn flag(&self, world: &World, item: ObjectId, name: &str) -> bool {
        matches!(self.read(world, item, name), Value::Bool(true))
    }

    pub fn text_of(&self, world: &World, item: ObjectId, name: &str) -> String {
        let engine = world.engine();
        engine
            .to_js_string(&engine.read_by_name(item, name))
            .to_string()
    }

    /// Clicks the item named `object_name` at its centre.
    pub fn click(&self, world: &mut World, object_name: &str) -> Outcome {
        let button = self.item(world, object_name)?;
        let visible = self.flag(world, button, "visible");
        let enabled = self.flag(world, button, "enabled");
        expect!(
            visible && enabled,
            "{object_name} cannot be clicked (visible {visible}, enabled {enabled})"
        );
        let (x, y) = self.at(world, button, 0.5, 0.5)?;
        world.click_at(x, y)
    }

    /// Whether a visible item shows `text` (a Text or Label's `text`).
    pub fn shows(&self, world: &World, text: &str) -> Outcome<bool> {
        Ok(matches!(
            self.call(world, "brickShows", &[Value::from(text)])?,
            Value::Bool(true)
        ))
    }

    /// Presses a key as keybindings.json spells it ("escape", "mod+enter",
    /// "shift+tab", "arrowup"): mod is the platform's primary modifier.
    /// False when nothing in the window took it.
    pub fn press(&self, world: &mut World, spelt: &str) -> Outcome<bool> {
        let event = key_event(spelt)?;
        world.key(&event)
    }
}

/// A key as keybindings.json spells it, as a window is given it.
pub fn key_event(spelt: &str) -> Outcome<KeyEvent> {
    let mut modifiers = Modifiers::empty();
    let mut code = 0;
    let mut letter: Option<String> = None;
    // A key the scenario quotes ("/") is the key itself.
    let quoted = spelt.chars().count() == 3 && spelt.starts_with('"') && spelt.ends_with('"');
    let tokens: Vec<String> = if quoted {
        vec![spelt[1..spelt.len() - 1].to_owned()]
    } else {
        spelt.to_lowercase().split('+').map(str::to_owned).collect()
    };
    for token in tokens {
        match token.as_str() {
            "mod" => modifiers |= primary(),
            "ctrl" => modifiers |= Modifiers::CONTROL,
            "alt" => modifiers |= Modifiers::ALT,
            "shift" => modifiers |= Modifiers::SHIFT,
            "meta" | "cmd" => modifiers |= Modifiers::META,
            "escape" | "esc" => code = key::ESCAPE,
            "enter" | "return" => code = key::RETURN,
            "space" => code = key::SPACE,
            "tab" => code = key::TAB,
            "backspace" => code = key::BACKSPACE,
            "delete" => code = key::DELETE,
            "up" | "arrowup" => code = key::UP,
            "down" | "arrowdown" => code = key::DOWN,
            "left" | "arrowleft" => code = key::LEFT,
            "right" | "arrowright" => code = key::RIGHT,
            "home" => code = key::HOME,
            "end" => code = key::END,
            "pageup" => code = key::PAGE_UP,
            "pagedown" => code = key::PAGE_DOWN,
            single if single.chars().count() == 1 => {
                let c = single.chars().next().unwrap_or(' ');
                code = c.to_ascii_uppercase() as i32;
                letter = Some(single.to_owned());
            }
            "f1" | "f2" | "f3" | "f4" | "f5" | "f6" | "f7" | "f8" | "f9" | "f10" | "f11"
            | "f12" => {
                let n: i32 = token[1..].parse().unwrap_or(1);
                code = key::F1 + n - 1;
            }
            _ => fail!("{spelt} is not a key"),
        }
    }
    // Shift+Tab arrives as Backtab.
    if code == key::TAB && modifiers.contains(Modifiers::SHIFT) {
        code = key::BACKTAB;
    }
    let mut event = KeyEvent::press(code).with_modifiers(modifiers);
    if modifiers.is_empty() || modifiers == Modifiers::SHIFT {
        let text = match code {
            c if c == key::RETURN => Some("\r".to_owned()),
            c if c == key::SPACE => Some(" ".to_owned()),
            c if c == key::TAB => Some("\t".to_owned()),
            _ => letter.map(|l| {
                if modifiers.contains(Modifiers::SHIFT) {
                    l.to_uppercase()
                } else {
                    l
                }
            }),
        };
        if let Some(text) = text {
            event = event.with_text(&text);
        }
    }
    Ok(event)
}

/// The platform's primary modifier: Ctrl, Command on macOS.
fn primary() -> Modifiers {
    if cfg!(target_os = "macos") {
        Modifiers::META
    } else {
        Modifiers::CONTROL
    }
}

/// The world's brick (fails the step when none is shown).
pub fn shown(world: &mut World) -> Outcome<Brick> {
    match world.part::<Shown>().0 {
        Some(brick) => Ok(brick),
        None => fail!("no brick is shown"),
    }
}

impl Brick {
    /// The item named `object_name` in `item`'s tree, `item` included.
    pub fn find_in(
        &self,
        world: &World,
        item: ObjectId,
        object_name: &str,
    ) -> Outcome<Option<ObjectId>> {
        Ok(
            match self.call(
                world,
                "brickFindIn",
                &[Value::Object(item), Value::from(object_name)],
            )? {
                Value::Object(found) => Some(found),
                _ => None,
            },
        )
    }
}

impl Brick {
    /// Where, in window coordinates, the match of `pattern` (a JS regular
    /// expression) is drawn by a text named `name` under `item`; the texts
    /// there are, instead, the failure.
    pub fn text_point(
        &self,
        world: &World,
        item: ObjectId,
        name: &str,
        pattern: &str,
    ) -> Outcome<(f64, f64)> {
        match self.call(
            world,
            "brickTextPoint",
            &[Value::Object(item), Value::from(name), Value::from(pattern)],
        )? {
            Value::Point(p) => Ok((p.x, p.y)),
            Value::String(seen) => fail!("no text named {name} draws {pattern}: {}", seen.as_str()),
            other => fail!("no point for {pattern}: {other:?}"),
        }
    }
}

impl Brick {
    /// The size of the window the brick is shown in.
    /// Over an item already on screen, that item's size.
    pub fn size(&self, world: &World) -> (f64, f64) {
        let read = |name: &str| match world.engine().read_by_name(self.probe, name) {
            Value::Int(n) => f64::from(n),
            Value::Real(r) => r,
            _ => 0.0,
        };
        (read("width"), read("height"))
    }

    /// The `n`th visible item named `object_name`, in document order.
    pub fn find_visible_nth(
        &self,
        world: &World,
        object_name: &str,
        n: usize,
    ) -> Outcome<Option<ObjectId>> {
        Ok(
            match self.call(
                world,
                "brickFindVisibleNth",
                &[Value::from(object_name), Value::Int(n as i32)],
            )? {
                Value::Object(found) => Some(found),
                _ => None,
            },
        )
    }
}

/// The probe's functions for a brick `over` an item the app shows: the
/// same lookups, walking the engine's tree of owners (where a Loader's
/// item, a delegate and a declared popup all are) instead of a probe's.
mod over {
    use ljos::prelude::{Engine, ObjectId, Value};

    use crate::fail;
    use crate::harness::{Failure, Outcome};
    use crate::world::World;

    fn name_of(engine: &Engine, item: ObjectId) -> String {
        engine
            .to_js_string(&engine.read_by_name(item, "objectName"))
            .to_string()
    }

    fn hidden(engine: &Engine, item: ObjectId) -> bool {
        matches!(engine.read_by_name(item, "visible"), Value::Bool(false))
    }

    /// Every item at or under `item`, depth first; under a hidden one
    /// nothing when `visible_only`.
    fn walk(engine: &Engine, item: ObjectId, visible_only: bool, out: &mut Vec<ObjectId>) {
        if visible_only && hidden(engine, item) {
            return;
        }
        out.push(item);
        for child in engine.children(item) {
            walk(engine, child, visible_only, out);
        }
    }

    fn first(
        engine: &Engine,
        from: ObjectId,
        visible_only: bool,
        matches: impl Fn(ObjectId) -> bool,
    ) -> Value {
        let mut items = Vec::new();
        walk(engine, from, visible_only, &mut items);
        items
            .into_iter()
            .find(|item| matches(*item))
            .map_or(Value::Null, Value::Object)
    }

    fn holds(engine: &Engine, item: ObjectId, text: &str, visible_only: bool) -> bool {
        let mut items = Vec::new();
        walk(engine, item, visible_only, &mut items);
        items.into_iter().any(|each| {
            let shown = engine.read_by_name(each, "text");
            !matches!(shown, Value::Undefined | Value::Null) && engine.to_js_string(&shown) == text
        })
    }

    fn map(engine: &Engine, item: ObjectId, x: f64, y: f64) -> Outcome<Value> {
        engine
            .invoke_by_name(
                item,
                "mapToItem",
                &[Value::Null, Value::from(x), Value::from(y)],
            )
            .map_err(|e| Failure(format!("mapToItem: {e:?}")))
    }

    fn size(engine: &Engine, item: ObjectId) -> (f64, f64) {
        (
            engine.read_by_name(item, "width").to_number(),
            engine.read_by_name(item, "height").to_number(),
        )
    }

    pub fn call(world: &World, root: ObjectId, function: &str, args: &[Value]) -> Outcome<Value> {
        let engine = world.engine();
        let object = |i: usize| match args.get(i) {
            Some(Value::Object(item)) => Ok(*item),
            other => fail!("{function} takes an item, not {other:?}"),
        };
        let text = |i: usize| {
            args.get(i)
                .map(|v| engine.to_js_string(v).to_string())
                .unwrap_or_default()
        };
        let number = |i: usize| args.get(i).map_or(0.0, Value::to_number);
        Ok(match function {
            "brickFind" => first(engine, root, false, |i| name_of(engine, i) == text(0)),
            "brickFindIn" => first(engine, object(0)?, false, |i| name_of(engine, i) == text(1)),
            "brickFindVisible" => first(engine, root, true, |i| name_of(engine, i) == text(0)),
            "brickVisibleIn" | "brickFindVisibleIn" => {
                first(engine, object(0)?, true, |i| name_of(engine, i) == text(1))
            }
            "brickVisibleBeside" => match engine.visual_parent(object(0)?) {
                Some(parent) => first(engine, parent, true, |i| name_of(engine, i) == text(1)),
                None => Value::Null,
            },
            "brickFindVisibleNth" => {
                let mut items = Vec::new();
                walk(engine, root, true, &mut items);
                items
                    .into_iter()
                    .filter(|i| name_of(engine, *i) == text(0))
                    .nth(number(1) as usize)
                    .map_or(Value::Null, Value::Object)
            }
            "brickShows" => Value::Bool(holds(engine, root, &text(0), true)),
            "brickShowsIn" => Value::Bool(holds(engine, object(0)?, &text(1), true)),
            "brickFindHolding" => first(engine, root, false, |i| {
                name_of(engine, i) == text(0) && holds(engine, i, &text(1), false)
            }),
            "brickFocused" => Value::Bool(!matches!(
                first(engine, root, false, |i| {
                    engine.read_by_name(i, "activeFocus") == Value::Bool(true)
                        && name_of(engine, i).starts_with(&text(0))
                }),
                Value::Null
            )),
            "brickAt" => {
                let item = object(0)?;
                let (width, height) = size(engine, item);
                map(engine, item, width * number(1), height * number(2))?
            }
            "brickAtPx" => map(engine, object(0)?, number(1), number(2))?,
            "brickTopIndex" => {
                let view = object(0)?;
                let x = engine.read_by_name(view, "contentX").to_number();
                let y = engine.read_by_name(view, "contentY").to_number();
                engine
                    .invoke_by_name(view, "indexAt", &[Value::from(x), Value::from(y + 1.0)])
                    .map_err(|e| Failure(format!("indexAt: {e:?}")))?
            }
            other => fail!("{other} is a probe's, not found over the app's own screen"),
        })
    }
}
