//! `shellLayouts` (src/controllers/shell_layouts.rs) over the loaders
//! `runtime` gives it: a layout tried, kept, gone back from, and one that
//! does not load, with small shells in the place of the shipped ones.

use std::path::Path;

use hal_c2_shell::Launch;
use hal_c2_shell::commands::Commands;
use hal_c2_shell::controller::{self, MAIN};
use hal_c2_shell::controllers::settings::Settings;
use hal_c2_shell::controllers::shell_layouts::{BACK, PREFERENCE};
use hal_c2_shell::json::Json;
use hal_c2_shell::qml::Roots;
use hal_c2_shell::runtime;
use ljos::{MapSource, ReloadFault};
use serde_json::json;
use tempfile::TempDir;

use crate::Hub;
use crate::common::compile_roots;

/// What the user's config dir has for a shell.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum File {
    None,
    Good,
    Broken,
}

impl File {
    const ALL: [File; 3] = [File::None, File::Good, File::Broken];

    pub fn text(self) -> Option<String> {
        match self {
            File::None => None,
            File::Good => Some(named("mine")),
            File::Broken => Some(BROKEN.to_owned()),
        }
    }
}

const BROKEN: &str = "import QtQuick\nWindow { Nonsense {} }\n";

/// The shipped layouts that load here; [`UNLOADABLE`] does not.
pub const LOADABLE: [&str; 2] = ["minimal", "terminal"];
pub const UNLOADABLE: &str = "dashboard";

fn named(name: &str) -> String {
    format!("import QtQuick\nWindow {{ objectName: \"{name}\" }}\n")
}

/// The app's QML and a config dir, compiled once for each shell file the
/// user may have.
pub struct Site {
    dir: TempDir,
    sources: Vec<MapSource>,
}

impl Site {
    pub fn new() -> Site {
        let dir = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let write = |path: &str, text: &str| {
            let path = dir.path().join(path);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, text).unwrap();
        };
        write(
            "app/Main.ljos",
            "import Ljos.Blocks\nShellLoader { source: \"shell.qml\"; fallback: \"Builtin.qml\" }\n",
        );
        write("app/Builtin.qml", &named("built-in"));
        for id in LOADABLE {
            write(&format!("app/{id}/shell.qml"), &named(id));
        }
        write(&format!("app/{UNLOADABLE}/shell.qml"), BROKEN);
        std::fs::create_dir_all(dir.path().join("config")).unwrap();
        let mut site = Site {
            dir,
            sources: Vec::new(),
        };
        let roots = Roots::one(site.dir.path().join("app")).with_user(site.config());
        for file in File::ALL {
            site.write(file);
            let source = compile_roots(&roots).source;
            site.sources.push(source);
        }
        site.write(File::None);
        site
    }

    fn config(&self) -> std::path::PathBuf {
        self.dir.path().join("config")
    }

    pub fn shell_file(&self) -> std::path::PathBuf {
        self.config().join("shell.qml")
    }

    fn write(&self, file: File) {
        let path = self.shell_file();
        match file.text() {
            Some(text) => std::fs::write(path, text).unwrap(),
            None if path.exists() => std::fs::remove_file(path).unwrap(),
            None => {}
        }
    }

    pub fn preferences(&self) -> Json {
        std::fs::read(self.config().join("preferences.json"))
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or(Json::Null)
    }

    /// The config dir of a user who has only `file`, and `kept` for a layout.
    pub fn reset(&self, file: File, kept: Option<&str>) {
        self.write(file);
        let saved = json!({"onboardingCompletedAt": "2026-01-01T00:00:00.000Z", PREFERENCE: kept});
        std::fs::write(self.config().join("preferences.json"), saved.to_string()).unwrap();
    }

    /// The app started on the config dir as it is.
    pub fn start(&self, file: File) -> Desk<'_> {
        let hub = Hub::with(Launch {
            config_dir: Some(self.config()),
            ..Launch::default()
        })
        .hosted();
        hub.engine
            .set_component_source(self.sources[file as usize].clone());
        runtime::open(&hub.engine).unwrap();
        controller::set_window_opener(&hub.engine, runtime::open_window);
        hub.advance(1);
        Desk { hub, site: self }
    }
}

/// The app running in a [`Site`].
pub struct Desk<'a> {
    pub hub: Hub,
    site: &'a Site,
}

impl Desk<'_> {
    /// The user's shell file is now `file`, and the app followed it.
    pub fn write(&self, file: File) {
        self.site.write(file);
        self.hub
            .engine
            .set_component_source(self.site.sources[file as usize].clone());
        runtime::reload(&self.hub.engine);
        self.hub.advance(1);
    }

    /// The last save of the user's shell file was refused, or a later one
    /// applied: the shell shown stays the last that loaded, as Ljós has it.
    pub fn refuse(&self, refused: bool) {
        self.fault(refused.then_some("shell.qml"));
    }

    fn fault(&self, file: Option<&str>) {
        let engine = &self.hub.engine;
        engine.set_last_reload_error(file.map(|file| ReloadFault {
            file: file.to_owned(),
            line: 2,
            column: 10,
            message: "Nonsense is not a type".to_owned(),
        }));
        runtime::reloaded(engine);
        self.hub.advance(1);
    }

    pub fn act(&self, action: &str, payload: Json) {
        self.hub.dispatch(action, payload);
        self.hub.advance(1);
    }

    pub fn try_layout(&self, id: &str) {
        self.act("shellLayout.try", json!({"id": id}));
    }

    /// The shortcut's command, wherever the user is.
    pub fn press_back(&self) {
        assert!(Commands::of(&self.hub.engine).run(&self.hub.engine, BACK));
        self.hub.advance(1);
    }

    /// The preference written by something other than the picker.
    pub fn prefer(&self, id: Option<&str>) {
        let engine = &self.hub.engine;
        assert!(Settings::of(engine).write_device(engine, PREFERENCE, json!(id)));
        self.hub.advance(1);
    }

    pub fn state(&self) -> Json {
        self.hub.published("shellLayouts")
    }

    /// The `objectName` of the shell window `id` shows.
    pub fn shown_in(&self, id: &str) -> String {
        let engine = &self.hub.engine;
        let window = runtime::root_of(engine, id).expect("a shell");
        engine
            .to_js_string(&engine.read_by_name(window, "objectName"))
            .to_string()
    }

    /// The ids of the layouts with `flag`.
    pub fn having(&self, flag: &str) -> Vec<String> {
        self.state()["layouts"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|l| l[flag] == true)
            .map(|l| l["id"].as_str().unwrap().to_owned())
            .collect()
    }

    fn toasts(&self) -> Vec<Json> {
        self.hub.published("toasts")["items"]
            .as_array()
            .cloned()
            .unwrap_or_default()
    }

    fn click(&self, toast: &Json, label: &str) {
        let action = toast["actions"]
            .as_array()
            .unwrap()
            .iter()
            .find(|a| a["label"] == label)
            .unwrap_or_else(|| panic!("{label}: {toast}"));
        self.act(
            "notification.action",
            json!({"id": toast["id"], "actionId": action["id"]}),
        );
    }
}

fn read(path: &Path) -> String {
    std::fs::read_to_string(path).unwrap()
}

#[test]
fn a_layout_is_tried_without_saving_it_and_gone_back_from() {
    let site = Site::new();
    site.reset(File::Good, None);
    let desk = site.start(File::Good);
    let before = (site.preferences(), read(&site.shell_file()));
    assert_eq!(desk.shown_in(MAIN), "mine");

    desk.try_layout("minimal");
    assert_eq!(desk.shown_in(MAIN), "minimal");
    assert_eq!(desk.state()["trying"], "minimal");
    assert_eq!(
        (desk.having("current"), desk.having("kept")),
        (vec!["minimal".to_owned()], vec!["yours".to_owned()])
    );
    let toast = desk.toasts().remove(0);
    assert_eq!(toast["title"], "Trying the Minimal layout");

    // Another takes its notice.
    desk.try_layout("terminal");
    assert_eq!(desk.shown_in(MAIN), "terminal");
    let toasts = desk.toasts();
    assert_eq!(toasts.len(), 1, "{toasts:?}");
    assert_eq!(toasts[0]["title"], "Trying the Terminal layout");

    desk.press_back();
    assert_eq!(desk.shown_in(MAIN), "mine");
    assert_eq!(desk.state()["trying"], "");
    assert!(desk.toasts().is_empty());
    assert_eq!((site.preferences(), read(&site.shell_file())), before);
}

#[test]
fn the_notice_keeps_the_layout_or_goes_back() {
    let site = Site::new();
    site.reset(File::Good, None);
    let desk = site.start(File::Good);
    desk.try_layout("minimal");
    desk.click(&desk.toasts()[0], "Back to what I had");
    assert_eq!(desk.shown_in(MAIN), "mine");

    desk.try_layout("minimal");
    desk.click(&desk.toasts()[0], "Keep");
    assert_eq!(desk.shown_in(MAIN), "minimal");
    assert_eq!(desk.having("kept"), ["minimal"]);
    assert!(desk.toasts().is_empty());
    assert_eq!(site.preferences()[PREFERENCE], "minimal");
    drop(desk);

    // The next start opens with it, and the user's own is still theirs.
    let desk = site.start(File::Good);
    assert_eq!(desk.shown_in(MAIN), "minimal");
    desk.try_layout("yours");
    assert_eq!(desk.shown_in(MAIN), "mine");
    desk.act("shellLayout.keep", json!({}));
    assert_eq!(site.preferences()[PREFERENCE], Json::Null);
}

/// Closed, the notice does not come back with the next layout tried.
#[test]
fn a_notice_the_user_closed_stays_closed_while_they_try() {
    let site = Site::new();
    site.reset(File::None, None);
    let desk = site.start(File::None);
    desk.try_layout("minimal");
    let id = desk.toasts()[0]["id"].clone();
    desk.act("notification.dismiss", json!({"id": id}));
    desk.try_layout("terminal");
    assert!(desk.toasts().is_empty());
    assert_eq!(desk.state()["trying"], "terminal");
}

#[test]
fn a_layout_that_does_not_load_gives_back_the_one_before_and_says_why() {
    let site = Site::new();
    site.reset(File::Good, Some("minimal"));
    let desk = site.start(File::Good);
    desk.try_layout(UNLOADABLE);
    assert_eq!(desk.shown_in(MAIN), "minimal");
    let state = desk.state();
    assert_eq!(state["trying"], "");
    assert_eq!(state["error"]["id"], UNLOADABLE);
    let why = state["error"]["text"].as_str().unwrap();
    assert!(why.contains("Nonsense"), "{why}");
    let toasts = desk.toasts();
    assert_eq!(toasts.len(), 1, "{toasts:?}");
    assert_eq!(toasts[0]["title"], "The Dashboard layout did not load");
    assert_eq!(site.preferences()[PREFERENCE], "minimal");

    // Nor does the user's own, once it is broken.
    desk.write(File::Broken);
    desk.try_layout("yours");
    assert_eq!(desk.shown_in(MAIN), "minimal");
    assert_eq!(desk.state()["error"]["title"], "Your layout did not load");

    // The next one that does clears it.
    desk.try_layout("terminal");
    assert_eq!(desk.state()["error"], Json::Null);
}

/// Ljós refuses such a save and goes on with the version before it, which is
/// not what the user would get by choosing their layout.
#[test]
fn the_users_layout_is_not_tried_while_its_last_save_is_refused() {
    let site = Site::new();
    site.reset(File::Good, Some("minimal"));
    let desk = site.start(File::Good);
    desk.try_layout("terminal");
    desk.refuse(true);
    desk.try_layout("yours");
    assert_eq!(desk.shown_in(MAIN), "minimal");
    let state = desk.state();
    assert_eq!(state["trying"], "");
    assert_eq!(state["error"]["title"], "Your layout did not load");
    let toasts = desk.toasts();
    assert_eq!(toasts.len(), 1, "{toasts:?}");
    assert_eq!(
        toasts[0]["description"],
        "You are back at the layout you had. shell.qml:2:10: Nonsense is not a type"
    );

    // Mended, it is tried as any other.
    desk.refuse(false);
    desk.try_layout("yours");
    assert_eq!(desk.shown_in(MAIN), "mine");
    assert_eq!(desk.state()["error"], Json::Null);
}

#[test]
fn a_plugin_that_does_not_load_says_nothing_of_the_users_layout() {
    let site = Site::new();
    site.reset(File::Good, Some("minimal"));
    let desk = site.start(File::Good);
    desk.fault(Some("file:///cache/mc-plugins/weather/Panel.qml"));
    desk.try_layout("yours");
    assert_eq!(desk.shown_in(MAIN), "mine");
    assert_eq!(desk.state()["trying"], "yours");
}

#[test]
fn a_kept_layout_that_no_longer_loads_opens_the_built_in_one() {
    let site = Site::new();
    site.reset(File::None, Some(UNLOADABLE));
    let desk = site.start(File::None);
    assert_eq!(desk.shown_in(MAIN), "built-in");
    assert_eq!(desk.state()["error"]["id"], UNLOADABLE);
    // It is not the user's shell that failed.
    assert_eq!(runtime::user_shell_failed(&desk.hub.engine), None);
    desk.try_layout("builtin");
    desk.act("shellLayout.keep", json!({}));
    assert_eq!(desk.state()["error"], Json::Null);
    assert_eq!(site.preferences()[PREFERENCE], Json::Null);
}
