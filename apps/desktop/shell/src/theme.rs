//! `Theme` in `HalC2.Shell`, desktop-qt's ThemeStore: the theme the theme
//! controller publishes as `theme` (the base), with `<configDir>/theme.json`
//! on top, as properties the bricks bind.
//!
//! `palette` is the object itself, notified on every change: the bricks write
//! `Theme.palette.color(role, fallback)`, and reading `palette` is what makes
//! such a call re-run when the theme changes (a call records no dependency).
//!
//! theme.json is watched: an edit reloads it. The OS watcher runs on a
//! thread of its own and the shell hears of it through the waker
//! ([`set_wake`]), then calls [`deliver`] on the Engine thread, as
//! `folders/watch.rs` does.
//!
//! `fontUi` is the application's font ([`set_application_font`]), set from
//! the saved theme before the root is made and again whenever it changes.

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::{Arc, Mutex, PoisonError};

use ljos::item::Font;
use ljos::ljos_engine::{OverrideContent, OverrideId, RestoreMode};
use ljos::prelude::{
    Atom, Color, Cx, Engine, ObjectId, PropIndex, QmlObject, Value, qml_impl, qml_singleton,
};
use notify::{RecommendedWatcher, RecursiveMode, Watcher};

use crate::bridge::Bridge;
use crate::json::Json;
use crate::platform_window;

mod roles;
pub(crate) use roles::deepened_under_white;
pub mod tokens;

#[derive(Debug, QmlObject)]
#[qml(module = "HalC2.Shell", name = "Theme", uncreatable)]
#[qml_singleton]
pub struct ThemeStore {
    #[qml(notify, readonly)]
    loaded: bool,
    #[qml(notify, readonly)]
    base_loaded: bool,
    #[qml(constant, readonly)]
    path: Atom,
    #[qml(notify, readonly)]
    id: Atom,
    #[qml(notify, readonly)]
    name: Atom,
    #[qml(notify, readonly)]
    appearance: Atom,
    #[qml(notify, readonly)]
    follows_system_appearance: bool,
    #[qml(notify, readonly)]
    last_error: Atom,
    #[qml(notify, readonly)]
    palette: Option<ObjectId>,
    #[qml(notify, readonly)]
    link: Color,
    #[qml(notify, readonly)]
    radius: f64,
    // The radius scale from `radius` (R): xs R/2, sm 3R/4, md R, lg 3R/2,
    // xl 2R. Popovers and dialogs are lg; a radius nested in padding p is
    // the outer one less p.
    #[qml(notify, readonly)]
    radius_xs: f64,
    #[qml(notify, readonly)]
    radius_sm: f64,
    #[qml(notify, readonly)]
    radius_md: f64,
    #[qml(notify, readonly)]
    radius_lg: f64,
    #[qml(notify, readonly)]
    radius_xl: f64,
    /// Fully round: a Rectangle clamps its radius to half its shorter side.
    #[qml(constant, readonly)]
    radius_pill: f64,
    #[qml(constant, readonly, rename = "type", object = "ThemeTypeRamp")]
    type_ramp: Option<ObjectId>,
    #[qml(constant, readonly, object = "ThemeSpace")]
    space: Option<ObjectId>,
    #[qml(constant, readonly, object = "ThemeControls")]
    control: Option<ObjectId>,
    #[qml(constant, readonly, object = "ThemeSizes")]
    icon: Option<ObjectId>,
    /// The header line a thread, its right panel and a Space page share:
    /// each header is this tall, so their hairlines meet.
    #[qml(constant, readonly)]
    header_height: i32,
    /// Whether the interface font is monospaced, where weight barely
    /// separates and hierarchy is size and ink.
    #[qml(notify, readonly)]
    monospace: bool,
    #[qml(notify, readonly)]
    font_ui: Atom,
    #[qml(notify, readonly)]
    font_mono: Atom,
    #[qml(notify, readonly)]
    font_prompt: Atom,
    #[qml(notify, readonly)]
    font_terminal: Atom,
    #[qml(notify, readonly)]
    font_scale: f64,
    #[qml(notify, readonly)]
    font_size_prompt: i32,
    #[qml(notify, readonly)]
    font_size_code: i32,
    #[qml(notify, readonly)]
    font_size_terminal: i32,
    #[qml(notify, readonly)]
    window_opacity: f64,
    #[qml(notify, readonly)]
    window_transparent: bool,
    #[qml(notify, readonly)]
    window_blur: bool,
    #[qml(notify, readonly)]
    window_liquid_glass: bool,
    #[qml(notify, readonly)]
    frameless: bool,
    /// `window.menuBar`: the app menu bar in the window, where the system
    /// has no menu bar of its own (AppMenuBar). Off by default.
    #[qml(notify, readonly)]
    window_menu_bar: bool,
}

impl Default for ThemeStore {
    fn default() -> Self {
        let derived = Derived::of(&ThemeFile::default(), &Base::default());
        ThemeStore {
            loaded: false,
            base_loaded: false,
            path: Atom::from(""),
            id: Atom::from(""),
            name: Atom::from(""),
            appearance: Atom::from(derived.appearance.as_str()),
            follows_system_appearance: false,
            last_error: Atom::from(""),
            palette: None,
            link: derived.link,
            radius: derived.radius,
            radius_xs: (derived.radius * 0.5).round(),
            radius_sm: (derived.radius * 0.75).round(),
            radius_md: derived.radius,
            radius_lg: (derived.radius * 1.5).round(),
            radius_xl: (derived.radius * 2.0).round(),
            radius_pill: 9999.0,
            type_ramp: None,
            space: None,
            control: None,
            icon: None,
            header_height: 52,
            monospace: false,
            font_ui: Atom::from(""),
            font_mono: Atom::from(""),
            font_prompt: Atom::from(""),
            font_terminal: Atom::from(""),
            font_scale: 1.0,
            font_size_prompt: 14,
            font_size_code: 13,
            font_size_terminal: 12,
            window_opacity: 1.0,
            window_transparent: false,
            window_blur: false,
            window_liquid_glass: false,
            frameless: true,
            window_menu_bar: false,
        }
    }
}

#[qml_impl]
impl ThemeStore {
    /// A role's colour (`canvas`, `ink`, ...): theme.json's, then the base
    /// theme's, then `fallback`. In each, a role it lacks is read from the
    /// older role it renames or derived from the ones it has ([`roles`]).
    #[qml(invokable)]
    fn color(cx: &Cx, role: Atom, fallback: Value) -> Value {
        let found = drawn_color(cx.engine, &role);
        match (found, fallback) {
            (Some(color), _) => Value::Color(color),
            // A brick's fallback is often a string; the property it lands in
            // is a colour.
            (None, Value::String(s)) => Color::parse(&s).map_or(Value::String(s), Value::Color),
            (None, other) => other,
        }
    }

    #[qml(invokable)]
    fn reload(cx: &Cx) {
        reload(cx.engine);
    }
}

/// A role's colour as the bricks draw it: theme.json's, then the base
/// theme's ([`roles::resolve`]). `None` where neither has one.
pub fn drawn_color(engine: &Engine, role: &str) -> Option<Color> {
    let state = ThemeState::of(engine);
    if let Some(&solved) = state.legible.borrow().get(role) {
        return Some(solved);
    }
    let file = state.file.borrow();
    let base = state.base.borrow();
    let light = Derived::of(&file, &base).appearance == "light";
    let color = roles::resolve(&file.resolved, &base.colors, light, role);
    if let Some(color) = color
        && roles::legible_ratio(role).is_some()
    {
        state.legible.borrow_mut().insert(role.to_owned(), color);
    }
    color
}

/// A role's colour as the bricks would draw it were `colors` the theme.
pub(crate) fn palette_color(
    colors: &serde_json::Map<String, Json>,
    light: bool,
    role: &str,
) -> Option<Color> {
    roles::resolve(&serde_json::Map::new(), colors, light, role)
}

/// Whether theme.json is loaded (`Theme.loaded`).
pub fn file_loaded(engine: &Engine) -> bool {
    ThemeState::of(engine).file.borrow().loaded
}

/// Why theme.json could not be read, empty when it can (`Theme.lastError`).
pub fn file_error(engine: &Engine) -> String {
    ThemeState::of(engine).file.borrow().last_error.clone()
}

/// The appearance drawn, "light" or "dark" (`Theme.appearance`).
pub fn drawn_appearance(engine: &Engine) -> String {
    let state = ThemeState::of(engine);
    Derived::of(&state.file.borrow(), &state.base.borrow()).appearance
}

/// theme.json as last read.
#[derive(Default)]
struct ThemeFile {
    loaded: bool,
    id: String,
    name: String,
    appearance: String,
    colors: serde_json::Map<String, Json>,
    variants: serde_json::Map<String, Json>,
    /// `colors` with the variant of the appearance on top.
    resolved: serde_json::Map<String, Json>,
    radius: String,
    font_ui: String,
    font_mono: String,
    follows_system_appearance: bool,
    window_opacity: f64,
    window_transparent: bool,
    window_blur: bool,
    window_liquid_glass: bool,
    frameless: bool,
    window_menu_bar: bool,
    last_content: Option<Vec<u8>>,
    last_error: String,
}

/// What the theme controller published.
#[derive(Default, PartialEq)]
struct Base {
    theme: Json,
    colors: serde_json::Map<String, Json>,
    appearance: String,
    radius: Option<f64>,
    font_ui: String,
    font_mono: String,
}

#[derive(Default)]
struct ThemeState {
    path: RefCell<Option<PathBuf>>,
    file: RefCell<ThemeFile>,
    base: RefCell<Base>,
    /// The application font as the host set it: the desktop's.
    desktop_font: RefCell<Option<Font>>,
    /// The config directory's watcher, while there is one.
    watcher: RefCell<Option<RecommendedWatcher>>,
    tokens: RefCell<Option<tokens::Tokens>>,
    design_overrides: RefCell<Vec<(ObjectId, PropIndex, OverrideId)>>,
    /// The roles solved for contrast ([`roles::legible_ratio`]), which every
    /// field and button asks for, until the theme changes.
    legible: RefCell<HashMap<String, Color>>,
    /// How many times the theme was shown ([`show`]).
    shows: Cell<u64>,
    changes: Arc<Changes>,
}

type Wake = Arc<dyn Fn() + Send + Sync>;

/// What the watcher thread leaves for the Engine thread.
#[derive(Default)]
struct Changes {
    pending: Mutex<bool>,
    wake: Mutex<Option<Wake>>,
}

impl Changes {
    fn push(&self) {
        *self.pending.lock().unwrap_or_else(PoisonError::into_inner) = true;
        let wake = self
            .wake
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        if let Some(wake) = wake {
            wake();
        }
    }

    fn take(&self) -> bool {
        std::mem::take(&mut *self.pending.lock().unwrap_or_else(PoisonError::into_inner))
    }
}

impl ThemeState {
    fn of(engine: &Engine) -> Rc<ThemeState> {
        engine.extension::<ThemeState>()
    }
}

/// Makes the engine's `Theme`, reading `<config_dir>/theme.json` when there
/// is one, and follows the `theme` the bridge publishes.
pub fn install(engine: &Engine, config_dir: Option<PathBuf>) {
    let obj = engine
        .singleton::<ThemeStore>()
        .expect("HalC2.Shell is registered");
    let path = config_dir.map(|dir| dir.join("theme.json"));
    let cx = Cx::new(engine, obj);
    let shown = path
        .as_ref()
        .map_or(String::new(), |p| p.to_string_lossy().into_owned());
    let _ = cx.set(ThemeStore::PATH, Atom::from(shown.as_str()));
    let _ = cx.set(ThemeStore::PALETTE, Some(obj));
    let made = tokens::Tokens::new(engine, obj);
    let _ = cx.set(ThemeStore::TYPE_RAMP, made.ramp);
    let _ = cx.set(ThemeStore::SPACE, made.space);
    let _ = cx.set(ThemeStore::CONTROL, made.control);
    let _ = cx.set(ThemeStore::ICON, made.icon);
    let state = ThemeState::of(engine);
    *state.tokens.borrow_mut() = Some(made);
    // What desktop-qt starts from (`QGuiApplication::font()`): Ljós's is
    // the platform's, as Qt's is.
    *state.desktop_font.borrow_mut() = Some(Font::default());
    *state.watcher.borrow_mut() = path.as_ref().and_then(|p| watch(p, &state.changes));
    *state.path.borrow_mut() = path;
    Bridge::of(engine).watch(engine, "theme", apply_base_theme);
    platform_window::on_reduced_transparency(engine, show);
    platform_window::on_text_scale(engine, show);
    if let Some(theme) = Bridge::of(engine).published(engine, "theme") {
        apply_base_theme(engine, &theme);
    }
    reload(engine);
}

/// Watches the directory theme.json is in (one level), so it is seen made,
/// replaced (an editor's save), changed and removed. `None` when the
/// directory cannot be watched, as when there is none yet; the reason is
/// logged, as a shell that never sees theme.json change is otherwise silent.
fn watch(path: &std::path::Path, changes: &Arc<Changes>) -> Option<RecommendedWatcher> {
    let dir = path.parent()?;
    let name = path.file_name()?.to_owned();
    let changes = changes.clone();
    let mut watcher = notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
        if let Ok(event) = event
            && !event.kind.is_access()
            && event.paths.iter().any(|p| p.file_name() == Some(&name))
        {
            changes.push();
        }
    })
    .inspect_err(|error| eprintln!("[theme] cannot watch {}: {error}", dir.display()))
    .ok()?;
    watcher
        .watch(dir, RecursiveMode::NonRecursive)
        .inspect_err(|error| eprintln!("[theme] cannot watch {}: {error}", dir.display()))
        .ok()?;
    Some(watcher)
}

/// Says what to run, on any thread, when theme.json changed: post a message
/// to the Engine thread, which calls [`deliver`].
pub fn set_wake(engine: &Engine, wake: impl Fn() + Send + Sync + 'static) {
    let wake: Wake = Arc::new(wake);
    *ThemeState::of(engine)
        .changes
        .wake
        .lock()
        .unwrap_or_else(PoisonError::into_inner) = Some(wake);
}

/// Reads theme.json again when it changed. On the Engine thread.
pub fn deliver(engine: &Engine) {
    if ThemeState::of(engine).changes.take() {
        reload(engine);
    }
}

/// The family `fontUi` names now (theme.json's, else the saved theme's), or
/// "" for the desktop's.
pub fn application_font_family(engine: &Engine) -> String {
    let state = ThemeState::of(engine);
    let file = state.file.borrow();
    let base = state.base.borrow();
    Derived::of(&file, &base).font_ui
}

/// The family of the desktop's own font, the one the shell started from:
/// what text that names no font is drawn in while `fontUi` is "".
pub fn desktop_font_family(engine: &Engine) -> String {
    ThemeState::of(engine)
        .desktop_font
        .borrow()
        .as_ref()
        .map_or(String::new(), |f| f.family.to_string())
}

/// Makes `fontUi` the application font (desktop-qt's
/// `ThemeStore::applyInterfaceFont`): the desktop's font in that family.
/// What inherits its font takes it at once. A host calls it after
/// [`crate::start`] and before it makes the root; the theme calls it again
/// when `fontUi` changes.
pub fn set_application_font(engine: &Engine) {
    let family = application_font_family(engine);
    let Some(mut font) = ThemeState::of(engine).desktop_font.borrow().clone() else {
        return;
    };
    if !family.is_empty() {
        font.family = Atom::from(family.as_str());
    }
    ljos::set_application_font(engine, Some(&font));
}

/// The resolved theme the theme controller publishes (`ShellThemeState`).
fn apply_base_theme(engine: &Engine, theme: &Json) {
    let Some(map) = theme.as_object().filter(|m| !m.is_empty()) else {
        return;
    };
    let state = ThemeState::of(engine);
    if state.base.borrow().theme == *theme {
        return;
    }
    let text = |key: &str| {
        map.get(key)
            .and_then(Json::as_str)
            .unwrap_or_default()
            .to_owned()
    };
    *state.base.borrow_mut() = Base {
        theme: theme.clone(),
        colors: map
            .get("colors")
            .and_then(Json::as_object)
            .cloned()
            .unwrap_or_default(),
        appearance: text("appearance"),
        radius: map.get("radius").and_then(Json::as_f64),
        font_ui: text("fontUi"),
        font_mono: text("fontMono"),
    };
    {
        let mut file = state.file.borrow_mut();
        if file.loaded {
            resolve_colors(&mut file, &state.base.borrow());
        }
    }
    show(engine);
}

/// Reads theme.json again. A file that does not parse keeps the last good
/// theme (a half-written file must not flash the defaults).
fn reload(engine: &Engine) {
    let state = ThemeState::of(engine);
    let Some(path) = state.path.borrow().clone() else {
        return;
    };
    let changed = {
        let mut file = state.file.borrow_mut();
        let base = state.base.borrow();
        match std::fs::read(&path) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                let had = file.loaded || file.last_content.is_some() || !file.last_error.is_empty();
                if had {
                    *file = ThemeFile::default();
                }
                had
            }
            Err(_) => {
                file.last_error = format!("Cannot read {}", path.display());
                true
            }
            Ok(content)
                if file.last_content.as_ref() == Some(&content)
                    && file.loaded
                    && file.last_error.is_empty() =>
            {
                false
            }
            Ok(content) => {
                match serde_json::from_slice::<Json>(&content) {
                    Ok(Json::Object(root)) => {
                        *file = parse_file(&root);
                        resolve_colors(&mut file, &base);
                    }
                    Ok(_) => file.last_error = "theme.json: not an object".into(),
                    Err(e) => file.last_error = format!("theme.json: {e}"),
                }
                file.last_content = Some(content);
                true
            }
        }
    };
    if changed {
        show(engine);
    }
}

fn parse_file(root: &serde_json::Map<String, Json>) -> ThemeFile {
    let text = |v: Option<&Json>| v.and_then(Json::as_str).unwrap_or_default().to_owned();
    let object = |v: Option<&Json>| v.and_then(Json::as_object).cloned().unwrap_or_default();
    let id = root
        .get("id")
        .and_then(Json::as_str)
        .unwrap_or("shell")
        .to_owned();
    let name = root
        .get("name")
        .and_then(Json::as_str)
        .map_or_else(|| id.clone(), str::to_owned);
    let fonts = object(root.get("fonts"));
    let window = object(root.get("window"));
    let flag =
        |key: &str, default: bool| window.get(key).and_then(Json::as_bool).unwrap_or(default);
    ThemeFile {
        loaded: true,
        name,
        id,
        appearance: if text(root.get("appearance")) == "light" {
            "light"
        } else {
            "dark"
        }
        .into(),
        colors: object(root.get("colors")),
        variants: object(root.get("variants")),
        resolved: Default::default(),
        radius: text(root.get("radius")),
        font_ui: text(fonts.get("ui")),
        font_mono: text(fonts.get("mono")),
        follows_system_appearance: flag("followSystemAppearance", false),
        window_opacity: window
            .get("opacity")
            .and_then(Json::as_f64)
            .unwrap_or(1.0)
            .clamp(0.1, 1.0),
        window_transparent: flag("transparent", false),
        window_blur: flag("blur", false),
        window_liquid_glass: flag("liquidGlass", false),
        frameless: flag("frameless", true),
        window_menu_bar: flag("menuBar", false),
        last_content: None,
        last_error: String::new(),
    }
}

fn resolve_colors(file: &mut ThemeFile, base: &Base) {
    // Following, the file's variants track the app's appearance (the theme
    // controller's, the system's in its system mode); dark before it says.
    if file.follows_system_appearance {
        file.appearance = if base.appearance == "light" {
            "light"
        } else {
            "dark"
        }
        .into();
    }
    let mut resolved = serde_json::Map::new();
    let variant = file
        .variants
        .get(&file.appearance)
        .and_then(Json::as_object)
        .cloned()
        .unwrap_or_default();
    for colors in [&file.colors, &variant] {
        for (role, value) in colors {
            if is_role_name(role) && value.as_str().is_some_and(is_safe_color_value) {
                resolved.insert(role.clone(), value.clone());
            }
        }
    }
    file.resolved = resolved;
}

fn is_role_name(name: &str) -> bool {
    let mut chars = name.chars();
    chars.next().is_some_and(|c| c.is_ascii_lowercase()) && chars.all(|c| c.is_ascii_alphanumeric())
}

fn is_safe_color_value(value: &str) -> bool {
    !value.is_empty()
        && value.len() < 128
        && value
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || "#(),.%/ -".contains(c))
}

/// A CSS colour as Ljós reads one: CSS hex puts alpha last (#rrggbbaa),
/// Qt's and Ljós's first (#aarrggbb).
pub fn parse_css_color(value: &str) -> Option<Color> {
    let v = value.trim();
    if let Some(hex) = v.strip_prefix('#') {
        if hex.len() == 8 {
            return Color::parse(&format!("#{}{}", &hex[6..8], &hex[0..6]));
        }
        if hex.len() == 4 {
            let d: Vec<char> = hex.chars().collect();
            let pair = |c: char| format!("{c}{c}");
            return Color::parse(&format!(
                "#{}{}{}{}",
                pair(d[3]),
                pair(d[0]),
                pair(d[1]),
                pair(d[2])
            ));
        }
    }
    Color::parse(v)
}

/// The values the properties show.
struct Derived {
    appearance: String,
    link: Color,
    radius: f64,
    font_ui: String,
    font_mono: String,
    font_prompt: String,
    font_terminal: String,
    font_scale: f64,
    prompt: i32,
    code: i32,
    terminal: i32,
}

impl Derived {
    fn of(file: &ThemeFile, base: &Base) -> Derived {
        let installed = ljos::font_families();
        let appearance = if file.loaded {
            file.appearance.clone()
        } else {
            base.appearance.clone()
        };
        let link = if appearance == "light" {
            "#1d4ed8"
        } else {
            "#60a5fa"
        };
        let font_ui = first_font_family(
            if file.font_ui.is_empty() {
                &base.font_ui
            } else {
                &file.font_ui
            },
            true,
            &installed,
        );
        let font_mono = fixed_width(
            first_font_family(
                if file.font_mono.is_empty() {
                    &base.font_mono
                } else {
                    &file.font_mono
                },
                false,
                &installed,
            ),
            &installed,
        );
        let own = |key: &str| {
            base.theme
                .get(key)
                .and_then(Json::as_str)
                .unwrap_or_default()
        };
        let size = |part: &str, fallback: i32| {
            base.theme
                .pointer(&format!("/fontSizes/{part}"))
                .and_then(Json::as_i64)
                .filter(|s| *s > 0)
                .map_or(fallback, |s| s as i32)
        };
        Derived {
            link: Color::parse(link).expect("a hex colour"),
            radius: file_radius(&file.radius).unwrap_or(base.radius.unwrap_or(8.0)),
            font_prompt: if own("fontPrompt").is_empty() {
                font_ui.clone()
            } else {
                first_font_family(own("fontPrompt"), false, &installed)
            },
            font_terminal: if own("fontTerminal").is_empty() {
                font_mono.clone()
            } else {
                fixed_width(
                    first_font_family(own("fontTerminal"), false, &installed),
                    &installed,
                )
            },
            font_scale: f64::from(size("interface", 16)) / 16.0,
            prompt: size("prompt", 14),
            code: size("code", 13),
            terminal: size("terminal", 12),
            appearance,
            font_ui,
            font_mono,
        }
    }
}

/// Whether the interface family is a fixed-pitch one, by its characters'
/// widths, as desktop-qt asks `QFontInfo::fixedPitch`.
fn is_monospace(family: &str) -> bool {
    !family.is_empty()
        && ljos::font_info(&Font {
            family: Atom::from(family),
            ..Font::default()
        })
        .fixed_pitch
}

/// "8", "8px" or "0.5rem" (a 16px root).
fn file_radius(value: &str) -> Option<f64> {
    let v = value.trim();
    if v.is_empty() {
        return None;
    }
    if let Some(rem) = v.strip_suffix("rem") {
        return Some(rem.trim().parse::<f64>().unwrap_or(0.0) * 16.0);
    }
    v.strip_suffix("px").unwrap_or(v).trim().parse().ok()
}

/// The theme's CSS font-family list as the one family Ljós is given: Ljós,
/// like Qt, reads a `font.family` with commas in it as one family name, so
/// the list is resolved here, in order, as CSS does. A named family wins
/// when this machine has it (case aside); a generic one ends the list:
/// the system's font (`system-ui`, and `-apple-system` or
/// `BlinkMacSystemFont` on Apple systems, which only Apple's browsers know)
/// is "" with `or_system`, the desktop's own font, as is `sans-serif`,
/// which macOS would otherwise answer with Helvetica; any other generic is
/// itself, for Ljós to resolve. `ui-monospace` and the other `ui-` names
/// only Apple's browsers know are passed over. A list of families this
/// machine lacks is its first, which Ljós falls back from.
fn first_font_family(list: &str, or_system: bool, installed: &[String]) -> String {
    resolve_font_list(list, or_system, installed, cfg!(target_vendor = "apple"))
}

fn resolve_font_list(list: &str, or_system: bool, installed: &[String], apple: bool) -> String {
    let mut first_named = None;
    for name in list
        .split(',')
        .map(|f| f.trim().trim_matches(|c| c == '"' || c == '\''))
        .filter(|f| !f.is_empty())
    {
        let lower = name.to_ascii_lowercase();
        let generic = match lower.as_str() {
            "-apple-system" | "blinkmacsystemfont" if apple => "system-ui",
            "-apple-system" | "blinkmacsystemfont" | "ui-monospace" | "ui-serif" | "ui-rounded" => {
                continue;
            }
            "ui-sans-serif" => "system-ui",
            g if GENERIC_FAMILIES.contains(&g) => g,
            _ => {
                if installed.iter().any(|i| i.eq_ignore_ascii_case(name)) {
                    return name.to_owned();
                }
                first_named.get_or_insert(name);
                continue;
            }
        };
        return match generic {
            "system-ui" | "sans-serif" if or_system => String::new(),
            _ => generic.to_owned(),
        };
    }
    first_named.unwrap_or_default().to_owned()
}

/// The CSS generic families Ljós resolves by name.
const GENERIC_FAMILIES: [&str; 6] = [
    "system-ui",
    "sans-serif",
    "serif",
    "monospace",
    "cursive",
    "fantasy",
];

/// A monospace family as the theme names it, or the generic `monospace`
/// when this machine lacks it: Ljós's own stand-in for a missing family is
/// proportional, which spreads a terminal's cells and unaligns code
/// (desktop-qt's `fixedWidth`). The one name, not a list: Ljós would read
/// "Family, monospace" as one family it lacks.
fn fixed_width(family: String, installed: &[String]) -> String {
    if family.is_empty()
        || GENERIC_FAMILIES.contains(&family.as_str())
        || installed.iter().any(|i| i.eq_ignore_ascii_case(&family))
    {
        family
    } else {
        "monospace".to_owned()
    }
}

/// Sets every property from the file and the base, and tells `palette`'s
/// readers the colours may have changed.
fn show(engine: &Engine) {
    let state = ThemeState::of(engine);
    state.legible.borrow_mut().clear();
    let Ok(obj) = engine.singleton::<ThemeStore>() else {
        return;
    };
    let turn = state.shows.get() + 1;
    state.shows.set(turn);
    // The end of the batch runs what waits on the properties, and on the
    // system's settings when one of those is why this runs. That may choose
    // another theme, so nothing of this one is borrowed by then.
    let (loaded, dark, link, (transparent, blur, glass), follows_system) = engine.batch(|| {
        let file = state.file.borrow();
        let base = state.base.borrow();
        let d = Derived::of(&file, &base);
        let cx = Cx::new(engine, obj);
        let atom = |s: &str| Atom::from(s);
        // Reduce Transparency: the window is solid, whatever the file asks.
        let see_through = file.loaded && !platform_window::reduced_transparency(engine);
        let _ = cx.set(ThemeStore::LOADED, file.loaded);
        let _ = cx.set(ThemeStore::BASE_LOADED, !base.theme.is_null());
        let _ = cx.set(ThemeStore::ID, atom(&file.id));
        let _ = cx.set(ThemeStore::NAME, atom(&file.name));
        let _ = cx.set(ThemeStore::APPEARANCE, atom(&d.appearance));
        let _ = cx.set(
            ThemeStore::FOLLOWS_SYSTEM_APPEARANCE,
            file.follows_system_appearance,
        );
        let _ = cx.set(ThemeStore::LAST_ERROR, atom(&file.last_error));
        let _ = cx.set(ThemeStore::LINK, d.link);
        let _ = cx.set(ThemeStore::RADIUS, d.radius);
        let _ = cx.set(ThemeStore::RADIUS_XS, (d.radius * 0.5).round());
        let _ = cx.set(ThemeStore::RADIUS_SM, (d.radius * 0.75).round());
        let _ = cx.set(ThemeStore::RADIUS_MD, d.radius);
        let _ = cx.set(ThemeStore::RADIUS_LG, (d.radius * 1.5).round());
        let _ = cx.set(ThemeStore::RADIUS_XL, (d.radius * 2.0).round());
        let monospace = is_monospace(&d.font_ui);
        let _ = cx.set(ThemeStore::MONOSPACE, monospace);
        if let Some(tokens) = &*state.tokens.borrow() {
            let system = platform_window::text_scale(engine);
            tokens.apply_type(engine, d.font_scale, system, monospace);
        }
        let _ = cx.set(ThemeStore::FONT_UI, atom(&d.font_ui));
        let _ = cx.set(ThemeStore::FONT_MONO, atom(&d.font_mono));
        let _ = cx.set(ThemeStore::FONT_PROMPT, atom(&d.font_prompt));
        let _ = cx.set(ThemeStore::FONT_TERMINAL, atom(&d.font_terminal));
        let _ = cx.set(ThemeStore::FONT_SCALE, d.font_scale);
        let _ = cx.set(ThemeStore::FONT_SIZE_PROMPT, d.prompt);
        let _ = cx.set(ThemeStore::FONT_SIZE_CODE, d.code);
        let _ = cx.set(ThemeStore::FONT_SIZE_TERMINAL, d.terminal);
        let _ = cx.set(
            ThemeStore::WINDOW_OPACITY,
            if see_through {
                file.window_opacity
            } else {
                1.0
            },
        );
        let _ = cx.set(
            ThemeStore::WINDOW_TRANSPARENT,
            see_through && file.window_transparent,
        );
        let _ = cx.set(ThemeStore::WINDOW_BLUR, see_through && file.window_blur);
        let _ = cx.set(
            ThemeStore::WINDOW_LIQUID_GLASS,
            see_through && file.window_liquid_glass,
        );
        let _ = cx.set(ThemeStore::FRAMELESS, !file.loaded || file.frameless);
        let _ = cx.set(ThemeStore::WINDOW_MENU_BAR, file.window_menu_bar);
        let _ = cx.notify(ThemeStore::PALETTE.index);
        (
            file.loaded,
            d.appearance != "light",
            d.link,
            (
                file.window_transparent,
                file.window_blur,
                file.window_liquid_glass,
            ),
            file.follows_system_appearance,
        )
    });
    // The theme chosen meanwhile is shown already.
    if state.shows.get() != turn {
        return;
    }
    // ShellRuntime::applyWindowTheme: what the window and the application
    // take from the theme.
    sync_design_colors(engine, dark, link);
    set_application_font(engine);
    platform_window::apply_window_theme(
        engine,
        loaded && transparent,
        loaded && blur,
        loaded && glass,
        follows_system,
        dark,
    );
}

/// Keeps `Ljos.Design.Colors` aligned with `HalC2.Shell.Theme` so
/// `Ljos.Components` (`Look`) and `Ljos.Charts` follow HAL-C2's active theme
/// and light/dark appearance override rather than OS-only `theme.json`.
fn sync_design_colors(engine: &Engine, dark: bool, link: Color) {
    let Some(colors) = engine.singleton_by_name("Ljos.Design", "Colors") else {
        return;
    };
    let state = ThemeState::of(engine);
    let first = |roles: &[&str]| roles.iter().find_map(|role| drawn_color(engine, role));
    let mut entries: Vec<(&'static str, Value)> = Vec::with_capacity(22);
    entries.push(("dark", Value::Bool(dark)));
    let push_color =
        |entries: &mut Vec<(&'static str, Value)>, name: &'static str, color: Option<Color>| {
            if let Some(c) = color {
                entries.push((name, Value::Color(c)));
            }
        };
    push_color(&mut entries, "canvas", first(&["canvas"]));
    push_color(&mut entries, "surface", first(&["surface"]));
    push_color(&mut entries, "surfaceRaised", first(&["surfaceRaised"]));
    push_color(
        &mut entries,
        "surfaceHover",
        first(&["toolbarControlHover", "sidebarRowHover"]),
    );
    push_color(
        &mut entries,
        "surfaceSelected",
        first(&["secondary", "surfaceRaised"]),
    );
    push_color(&mut entries, "border", first(&["border"]));
    push_color(&mut entries, "borderStrong", first(&["borderStrong"]));
    push_color(&mut entries, "focusRing", first(&["focus", "accent"]));
    push_color(&mut entries, "accent", first(&["accent"]));
    if let Some(fg) = first(&["accentForeground"]) {
        entries.push(("textOnAccent", Value::Color(fg)));
    } else if let Some(accent) = first(&["accent"]) {
        entries.push(("textOnAccent", Value::Color(roles::contrast_ink(accent))));
    }
    push_color(&mut entries, "text", first(&["text"]));
    push_color(&mut entries, "textMuted", first(&["textMuted"]));
    entries.push(("link", Value::Color(link)));
    if let Some(c) = first(&["error"]) {
        entries.push(("danger", Value::Color(c)));
        entries.push(("textOnDanger", Value::Color(roles::contrast_ink(c))));
    }
    if let Some(c) = first(&["warning"]) {
        entries.push(("warning", Value::Color(c)));
        entries.push(("textOnWarning", Value::Color(roles::contrast_ink(c))));
    }
    if let Some(c) = first(&["success"]) {
        entries.push(("success", Value::Color(c)));
        entries.push(("textOnSuccess", Value::Color(roles::contrast_ink(c))));
    }
    if let Some(c) = first(&["update", "accent"]) {
        entries.push(("info", Value::Color(c)));
        entries.push(("textOnInfo", Value::Color(roles::contrast_ink(c))));
    }
    push_color(&mut entries, "scrim", first(&["scrim"]));

    engine.batch(|| {
        for (obj, prop, id) in state.design_overrides.take() {
            let _ = engine.remove_override(obj, prop, id, RestoreMode::BindingOrValue);
        }
        let mut applied = Vec::with_capacity(entries.len());
        for (name, value) in entries {
            if let Some(prop) = engine.find_property(colors, name)
                && let Ok(id) = engine.push_override(colors, prop, OverrideContent::Value(value))
            {
                applied.push((colors, prop, id));
            }
        }
        *state.design_overrides.borrow_mut() = applied;
    });
}

#[cfg(test)]
mod tests {
    use super::{first_font_family, fixed_width, resolve_font_list};

    #[test]
    fn a_font_list_is_its_first_installed_family() {
        let installed = ["IBM Plex Sans".to_owned(), "Inter".to_owned()];
        let first = |list, or_system| first_font_family(list, or_system, &installed);
        assert_eq!(first("Inter", true), "Inter");
        assert_eq!(first("\"IBM Plex Sans\"", true), "IBM Plex Sans");
        // Past a family this machine lacks, and whatever the case.
        assert_eq!(first("\"No Such Family\", inter, system-ui", true), "inter");
        // The system's font is "", the desktop's...
        assert_eq!(first("\"No Such Family\", system-ui, sans-serif", true), "");
        assert_eq!(first("\"No Such Family\", sans-serif", true), "");
        // ...and ends the list, as in CSS, before a family installed after it.
        assert_eq!(first("system-ui, Inter", true), "");
        // Another generic is itself, for Ljós to resolve.
        assert_eq!(first("\"No Such Family\", system-ui", false), "system-ui");
        assert_eq!(first("'No Such Mono', monospace", false), "monospace");
        assert_eq!(first("monospace", false), "monospace");
        // Families alone: the first, which Ljós falls back from.
        assert_eq!(first("\"No Such Family\", Other", true), "No Such Family");
        assert_eq!(first("", true), "");
    }

    #[test]
    fn apple_names_are_the_system_font_only_on_apple_systems() {
        let installed = ["Segoe UI".to_owned(), "Helvetica Neue".to_owned()];
        let stack = "-apple-system, BlinkMacSystemFont, \"Segoe UI\", system-ui, sans-serif";
        let glass = "SF Pro Text, -apple-system, Helvetica Neue, system-ui, sans-serif";
        let resolve = |list, apple| resolve_font_list(list, true, &installed, apple);
        // macOS: the system's font, not Helvetica Neue or Segoe UI.
        assert_eq!(resolve(stack, true), "");
        assert_eq!(resolve(glass, true), "");
        // Elsewhere -apple-system is passed over, as browsers do.
        assert_eq!(resolve(stack, false), "Segoe UI");
        assert_eq!(resolve(glass, false), "Helvetica Neue");
        assert_eq!(resolve_font_list(stack, true, &[], false), "");
        // ui-monospace only Apple's browsers know: the next one.
        let mono = "ui-monospace, \"SF Mono\", Menlo, monospace";
        let menlo = ["Menlo".to_owned()];
        assert_eq!(resolve_font_list(mono, false, &menlo, true), "Menlo");
        assert_eq!(resolve_font_list(mono, false, &[], false), "monospace");
    }

    #[test]
    fn a_missing_monospace_family_falls_back_on_a_fixed_width_one() {
        let installed = ["JetBrains Mono".to_owned()];
        let fixed = |family: &str| fixed_width(family.to_owned(), &installed);
        assert_eq!(fixed("jetbrains mono"), "jetbrains mono");
        assert_eq!(fixed("No Such Mono"), "monospace");
        assert_eq!(fixed("monospace"), "monospace");
        assert_eq!(fixed(""), "");
    }
}
