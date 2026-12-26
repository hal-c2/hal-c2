//! The example shells (`apps/desktop/examples`) installed as a
//! user installs one, their files copied into the config dir, and made on
//! the checkout's bricks, as desktop-qt's tst_ShellExamples makes them: each
//! compiles, loads in place of the built-in shell, and shows what it is for.

use std::path::{Path, PathBuf};
use std::rc::Rc;

use hal_c2_shell::Launch;
use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::json::Json;
use hal_c2_shell::keybindings::qt;
use hal_c2_shell::mc::Disconnected;
use hal_c2_shell::qml::Roots;
use hal_c2_shell::runtime::{self, ShellRuntime};
use ljos::App;
use ljos::dev::Severity;
use ljos::item::PointerEvent;
use ljos::keys::KeyEvent;
use ljos::prelude::{Engine, ObjectId, Value};
use ljos::testing::TestWindow;
use tempfile::TempDir;

use crate::common::{FakeMc, call, compile_roots, number, text};

/// 2026-10-25T12:00:00Z, the dashboard's today.
const NOW_MS: f64 = 1_792_929_600_000.0;

const HEIGHT: f64 = 880.0;

/// [`Example::install`]'s name for the built-in shell.
const DEFAULT: &str = "default";

/// An example's shell in a window `width` wide.
struct Example {
    engine: Engine,
    window: TestWindow,
    root: ObjectId,
    height: f64,
    /// The MC the shell follows, when the test plays one.
    mc: Option<Rc<FakeMc>>,
    _home: TempDir,
}

impl Example {
    /// `name`'s files copied into a new config dir, beside the preferences
    /// of a user past onboarding, then the shell compiled and opened.
    /// [`DEFAULT`] copies none: the built-in shell, DefaultShell.
    fn install(name: &str, width: f64) -> Example {
        Example::install_with(name, width, None, |shell| shell, &[])
    }

    /// [`Example::install`], with `edit` made to its shell file first, as a
    /// user's copy may differ.
    fn install_edited(name: &str, width: f64, edit: impl Fn(String) -> String) -> Example {
        Example::install_with(name, width, None, edit, &[])
    }

    /// [`Example::install`] following the cluster through `mc`, which the
    /// test plays, in place of an MC it never reaches.
    fn install_on(name: &str, width: f64, mc: Option<Rc<FakeMc>>) -> Example {
        Example::install_with(name, width, mc, |shell| shell, &[])
    }

    /// [`Example::install_on`] with `edit` made to its shell file and `files`
    /// (name, content) written into the config dir beside the example's,
    /// such as a theme.json.
    fn install_with(
        name: &str,
        width: f64,
        mc: Option<Rc<FakeMc>>,
        edit: impl Fn(String) -> String,
        files: &[(&str, &str)],
    ) -> Example {
        Example::install_sized(name, (width, HEIGHT), mc, edit, files, false)
    }

    /// [`Example::install_with`] in a window of `size`, started with
    /// `--allow-local-folder-import` when `local_folders` is true: QML reads
    /// that once, so it cannot be turned on later.
    fn install_sized(
        name: &str,
        (width, height): (f64, f64),
        mc: Option<Rc<FakeMc>>,
        edit: impl Fn(String) -> String,
        files: &[(&str, &str)],
        local_folders: bool,
    ) -> Example {
        let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let config = home.path().join("config");
        std::fs::create_dir(&config).unwrap();
        if name != DEFAULT {
            for entry in std::fs::read_dir(examples().join(name)).unwrap() {
                let path = entry.unwrap().path();
                std::fs::copy(&path, config.join(path.file_name().unwrap())).unwrap();
            }
            // An example migrated to Ljós has a shell.ljos in place of its
            // shell.qml.
            let shell = ["shell.qml", "shell.ljos"]
                .map(|file| config.join(file))
                .into_iter()
                .find(|path| path.exists())
                .unwrap();
            let edited = edit(std::fs::read_to_string(&shell).unwrap());
            std::fs::write(&shell, edited).unwrap();
        }
        for (file, content) in files {
            std::fs::write(config.join(file), content).unwrap();
        }
        std::fs::write(
            config.join("preferences.json"),
            r#"{"onboardingCompletedAt":"2026-01-01T00:00:00.000Z"}"#,
        )
        .unwrap();
        // Compiled from a copy that stays, for what the files name beside
        // themselves (the dashboard's cat) is found from where they were
        // compiled, and `compile_roots` shares one compile between the
        // installs of the same files.
        let roots = Roots::checkout().with_user(kept_copy(&config));
        let compiled = compile_roots(&roots);
        let errors: Vec<String> = compiled
            .diagnostics
            .iter()
            .filter(|d| d.severity == Severity::Error)
            .map(ToString::to_string)
            .collect();
        assert!(errors.is_empty(), "{name} compiles:\n{}", errors.join("\n"));

        let engine = App::new("test")
            .register(hal_c2_shell::register)
            .build_engine();
        // As the app's shell: the shell's `Window` gets a window of its own,
        // where its popups find their overlay.
        ljos_controls::WindowSystem::of(&engine).set_host(|| {});
        // Before the shell starts, for its timers to start on the window's clock.
        let mut window = TestWindow::new(&engine, width, height);
        // On the window's clock: pinned on the engine's own before it, the time
        // the test began at would move with how long the window took to make.
        engine.set_wall_clock_origin(Some(NOW_MS));
        let disconnected = Rc::new(Disconnected::default());
        let launch = Launch {
            config_dir: Some(config),
            ..Launch::default()
        };
        match &mc {
            Some(mc) => hal_c2_shell::start(
                &engine,
                &Launch {
                    mc_origin: Some("http://127.0.0.1:1".into()),
                    allow_local_folder_import: local_folders,
                    ..launch
                },
                mc.clone(),
            ),
            None => hal_c2_shell::start(&engine, &launch, disconnected.clone()),
        }
        engine.set_component_source(compiled.source);
        hal_c2_shell::theme::set_application_font(&engine);
        runtime::open(&engine).unwrap();
        // The shell's `Window`, which the loader at the root shows as the
        // window.
        let root = runtime::window(&engine).unwrap();
        disconnected.deliver(&engine);
        window.show(root).unwrap();
        window.settle().unwrap();
        // Then resized to the test's size, as tst_ShellExamples resizes it.
        for (name, size) in [("width", width), ("height", height)] {
            engine.write_by_name(root, name, Value::from(size)).unwrap();
        }
        window.settle().unwrap();
        let example = Example {
            engine,
            window,
            root,
            height,
            mc,
            _home: home,
        };
        assert_eq!(
            example.runtime("lastError"),
            "",
            "{name} loads without an error"
        );
        assert_eq!(
            example.runtime("usingUserShell"),
            (name != DEFAULT).to_string(),
            "{name} is shown"
        );
        example
    }

    fn runtime(&self, name: &str) -> String {
        let obj = self.engine.singleton::<ShellRuntime>().unwrap();
        self.engine
            .to_js_string(&self.engine.read_by_name(obj, name))
            .to_string()
    }

    /// The item named `name` in the window, shown or not.
    fn find(&self, name: &str) -> Option<ObjectId> {
        find_under(&self.engine, self.root, name)
    }

    /// The first CentreHost in the window: the brick that holds the route's
    /// page, found by what only it has, as tst_ShellExamples finds it by type.
    fn centre(&self) -> ObjectId {
        find_where(&self.engine, self.root, &|obj| {
            self.engine
                .find_property(obj, "conversationScrolled")
                .is_some()
        })
        .expect("the shell has a CentreHost")
    }

    fn item(&self, name: &str) -> ObjectId {
        self.find(name)
            .unwrap_or_else(|| panic!("the shell has no {name}"))
    }

    /// `item` in the window's tree of items, it and every item above it
    /// visible, as Qt's `isVisible`.
    fn visible(&self, item: ObjectId) -> bool {
        let content = match self.engine.read_by_name(self.root, "contentItem") {
            Value::Object(content) => Some(content),
            _ => None,
        };
        let mut at = item;
        loop {
            if self.engine.read_by_name(at, "visible") == Value::Bool(false) {
                return false;
            }
            if at == self.root || Some(at) == content {
                return true;
            }
            match parent(&self.engine, at) {
                Some(above) => at = above,
                None => return false,
            }
        }
    }

    /// The texts shown at or under `item`.
    fn texts(&self, item: ObjectId) -> Vec<String> {
        let mut found = Vec::new();
        if let Value::String(shown) = self.engine.read_by_name(item, "text")
            && self.visible(item)
        {
            found.push(shown.to_string());
        }
        for child in self.engine.children(item) {
            found.extend(self.texts(child));
        }
        found
    }

    /// Visible, with a size.
    fn shown(&self, item: ObjectId) -> bool {
        self.visible(item)
            && number(&self.engine, item, "width") > 0.0
            && number(&self.engine, item, "height") > 0.0
    }

    /// `item`'s top left in the window.
    fn at(&self, item: ObjectId) -> (f64, f64) {
        let (mut x, mut y) = (0.0, 0.0);
        let mut at = Some(item);
        while let Some(obj) = at {
            x += number(&self.engine, obj, "x");
            y += number(&self.engine, obj, "y");
            at = parent(&self.engine, obj);
        }
        (x, y)
    }

    fn width(&self, item: ObjectId) -> f64 {
        number(&self.engine, item, "width")
    }

    /// Presses and releases the left button on `item`'s middle.
    fn click(&mut self, item: ObjectId) {
        let (x, y) = self.at(item);
        let (x, y) = (
            x + self.width(item) / 2.0,
            y + number(&self.engine, item, "height") / 2.0,
        );
        let now = self.window.now();
        self.window.pointer(&PointerEvent::press(x, y, now));
        self.window.pointer(&PointerEvent::release(x, y, now));
        self.window.settle().unwrap();
    }

    fn advance(&mut self, ms: u64) {
        self.window.advance(ms).unwrap();
    }

    /// The system asks for less motion, or no longer does, while the shell
    /// runs.
    fn reduce_motion(&mut self, reduced: bool) {
        ljos::testing::update_system_prefs(&self.engine, |p| p.reduced_motion = reduced);
        self.window.settle().unwrap();
    }

    /// The thread list: the Sidebar brick, found by what only it has.
    fn sidebar(&self) -> ObjectId {
        find_where(&self.engine, self.root, &|obj| {
            self.engine.find_property(obj, "showBrand").is_some()
                && self.engine.find_property(obj, "showStage").is_some()
        })
        .expect("the shell has a Sidebar")
    }

    fn toggle_sidebar(&mut self) {
        Bridge::of(&self.engine).dispatch(&self.engine, "sidebar.toggle", Json::Null);
        self.window.settle().unwrap();
    }
}

/// `config`'s files copied to a directory named by what they hold, kept
/// for the rest of the run: the same files, whichever test installs them,
/// are the same directory. The files the shell reads from the config dir
/// itself are left out: a test's own theme.json is no other shell to compile.
fn kept_copy(config: &Path) -> PathBuf {
    use std::hash::{Hash, Hasher};
    use std::sync::Mutex;
    static COPYING: Mutex<()> = Mutex::new(());

    let mut files: Vec<(std::ffi::OsString, Vec<u8>)> = std::fs::read_dir(config)
        .unwrap()
        .map(|entry| entry.unwrap())
        .filter(|entry| {
            entry.file_name() != "preferences.json" && entry.file_name() != "theme.json"
        })
        .map(|entry| (entry.file_name(), std::fs::read(entry.path()).unwrap()))
        .collect();
    files.sort();
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    files.hash(&mut hasher);
    let kept = Path::new(env!("CARGO_TARGET_TMPDIR"))
        .join("example-shells")
        .join(format!("{:016x}", hasher.finish()));
    let _copying = COPYING.lock().unwrap_or_else(|e| e.into_inner());
    // Each file is looked at, for CI's cargo cache keeps the directories under
    // `target` and drops the files in them.
    std::fs::create_dir_all(&kept).unwrap();
    for (name, bytes) in &files {
        let file = kept.join(name);
        if std::fs::read(&file).is_ok_and(|held| held == *bytes) {
            continue;
        }
        // Written beside the directory and renamed into it, so another run
        // never reads half a file.
        let partial = kept.with_extension(format!("file-{}", std::process::id()));
        std::fs::write(&partial, bytes).unwrap();
        std::fs::rename(&partial, &file).unwrap();
    }
    kept
}

fn examples() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../examples")
}

fn parent(engine: &Engine, item: ObjectId) -> Option<ObjectId> {
    match engine.read_by_name(item, "parent") {
        Value::Object(parent) => Some(parent),
        _ => None,
    }
}

fn find_under(engine: &Engine, root: ObjectId, name: &str) -> Option<ObjectId> {
    find_where(engine, root, &|obj| text(engine, obj, "objectName") == name)
}

fn find_where(
    engine: &Engine,
    root: ObjectId,
    test: &dyn Fn(ObjectId) -> bool,
) -> Option<ObjectId> {
    if test(root) {
        return Some(root);
    }
    engine
        .children(root)
        .into_iter()
        .find_map(|child| find_where(engine, child, test))
}

/// What every example has: the thread's title in the window.
fn fits(example: &Example, width: f64) {
    let title = example.item("threadLabel");
    let (x, _) = example.at(title);
    assert!(
        x + example.width(title) <= width,
        "the thread's title ends at {} in a window {width} wide",
        x + example.width(title)
    );
}

#[test]
fn the_minimal_and_terminal_examples_load_at_every_width() {
    for name in ["minimal", "terminal"] {
        for width in [1400.0, 1000.0, 640.0] {
            let example = Example::install(name, width);
            fits(&example, width);
            let centre = example.centre();
            assert!(example.shown(centre), "{name} at {width} shows its centre");
        }
    }
}

#[test]
fn the_folders_example_puts_its_explorer_beside_or_under_the_threads() {
    for width in [1400.0, 1000.0, 640.0] {
        let mut example = Example::install("folders", width);
        fits(&example, width);
        let explorer = example.item("folderExplorer");
        let centre = example.centre();
        let threads = example.item("threadSidebar");
        // Under 768 the list is a rail of icons, and the list and the
        // explorer beside it an overlay shown over the centre when called for.
        let overlay = width < 768.0;
        if overlay {
            assert_eq!(
                example.engine.read_by_name(threads, "rail"),
                Value::Bool(true),
                "at {width}"
            );
            Bridge::of(&example.engine).dispatch(&example.engine, "sidebar.toggle", Json::Null);
            example.window.settle().unwrap();
        }
        assert!(example.visible(threads), "at {width}");
        assert!(example.shown(explorer), "at {width}");
        let (explorer_x, explorer_y) = example.at(explorer);
        let (threads_x, threads_y) = example.at(threads);
        if !overlay {
            assert!(example.at(centre).0 >= explorer_x + example.width(explorer));
        }
        assert!(example.width(centre) >= 300.0, "at {width}");
        if width >= 1100.0 {
            assert!(explorer_x >= threads_x + example.width(threads));
        } else {
            let threads_bottom = threads_y + number(&example.engine, threads, "height");
            assert!(explorer_y >= threads_bottom, "at {width}");
        }
    }
}

#[test]
fn the_dashboard_drawer_opens_on_its_cards_and_clock() {
    for width in [1400.0, 1000.0, 640.0] {
        let mut example = Example::install("dashboard", width);
        fits(&example, width);
        let engine = example.engine.clone();
        let drawer = example.item("drawer");
        assert!(!example.shown(drawer));
        engine
            .write_by_name(example.root, "drawerOpen", Value::Bool(true))
            .unwrap();
        for _ in 0..30 {
            example.advance(16);
        }
        assert_eq!(number(&engine, drawer, "opacity"), 1.0);
        assert!(example.shown(drawer));

        let (drawer_x, _) = example.at(drawer);
        let drawer_width = example.width(drawer);
        for name in [
            "clockCard",
            "workspaceCard",
            "calendarCard",
            "metersCard",
            "agentCard",
        ] {
            let card = example.item(name);
            assert!(example.shown(card), "{name} shows at {width}");
            // A DashCard's children are what it shows, through its own
            // `content` over ShellCard's.
            assert!(!example.texts(card).is_empty(), "{name} is empty");
            let left = example.at(card).0 - drawer_x;
            assert!(left >= 10.0, "{name} at {width} starts at {left}");
            assert!(
                left + example.width(card) <= drawer_width - 10.0,
                "{name} at {width} ends at {}",
                left + example.width(card)
            );
        }
        let branch = example.item("branchChip");
        let row = parent(&engine, branch).unwrap();
        assert!(example.width(branch) <= example.width(row));

        // Today's date and time, kept by the minute while the drawer is open.
        let clock = example.item("clockCard");
        let shown = example.texts(clock);
        assert!(shown.contains(&"25".to_owned()), "{shown:?}");
        assert!(shown.contains(&"10".to_owned()), "{shown:?}");
        let time = |shown: &[String]| {
            shown
                .iter()
                .find(|t| t.len() == 5 && t.as_bytes()[2] == b':')
                .cloned()
                .unwrap_or_else(|| panic!("a time in {shown:?}"))
        };
        let before = time(&shown);
        example.advance(60_000);
        assert_ne!(time(&example.texts(clock)), before, "the clock moves on");

        // The cat at play: Qt.labs.lottieqt loads CatPlaying.qml, its
        // LottieAnimation is Ready, and the agent's initial hides.
        let cat = example.item("mascotCat");
        assert_eq!(
            number(&engine, cat, "status"),
            1.0,
            "the cat's loader is Ready"
        );
        let Value::Object(playing) = engine.read_by_name(cat, "item") else {
            panic!("the cat's loader has an item");
        };
        assert_eq!(
            number(&engine, playing, "status"),
            2.0,
            "the LottieAnimation is Ready"
        );
        assert!(example.shown(playing), "the cat shows at {width}");
        let initial = example.item("mascotInitial");
        assert!(
            !example.visible(initial),
            "the initial hides behind the cat"
        );
    }
}

#[test]
fn the_glass_example_keeps_its_sidebar_beside_an_opaque_centre() {
    // Its toolbar is QtQuick.Controls.macOS's, which Ljós has on every
    // platform (hal-c2/ljos-ui#732), where Qt has it only on macOS: the
    // example loads everywhere, and at every width holds the glass sidebar
    // beside an opaque centre, under one title band. Example::install
    // asserts usingUserShell and an empty lastError.
    for width in [1400.0, 1000.0, 640.0] {
        let example = Example::install("glass", width);
        fits(&example, width);
        let centre = example.centre();
        assert!(example.shown(centre), "at {width} shows its centre");
        let navigation = example.item("glassNavigation");
        let content = example.item("glassContent");
        assert!(example.shown(content), "at {width}");
        if width >= 768.0 {
            assert!(example.shown(navigation), "at {width}");
            assert!(
                example.at(centre).0 >= example.at(navigation).0 + example.width(navigation),
                "the centre sits beside the sidebar at {width}"
            );
            assert!(
                example.shown(example.item("glassSidebarToggle")),
                "the toolbar shows at {width}"
            );
        }
    }
}

/// A press target: a MouseArea, a button, anything with `pressed`.
fn presses(engine: &Engine, item: ObjectId) -> bool {
    engine.find_property(item, "pressed").is_some()
}

/// `item` and the items it is in, up to the window's.
fn lineage(engine: &Engine, item: ObjectId) -> impl Iterator<Item = ObjectId> + '_ {
    std::iter::successors(Some(item), |&at| parent(engine, at))
}

/// A press target the user can reach: shown, some of it in the window and
/// not clipped away by an item it is in, and neither it nor an item it is
/// in disabled (as the content is under a sheet).
fn reachable(example: &Example, item: ObjectId) -> bool {
    presses(&example.engine, item)
        && example.shown(item)
        && on_screen(example, item)
        && lineage(&example.engine, item)
            .all(|at| example.engine.read_by_name(at, "enabled") != Value::Bool(false))
}

/// Some of `item` in the window, past the clip of every item it is in: a
/// place the user can press.
fn on_screen(example: &Example, item: ObjectId) -> bool {
    let engine = &example.engine;
    let rect = |at: ObjectId| {
        let (x, y) = example.at(at);
        (
            x,
            y,
            x + example.width(at),
            y + number(engine, at, "height"),
        )
    };
    let window = number(engine, example.root, "width");
    let (mut left, mut top, mut right, mut bottom) = rect(item);
    (left, top, right, bottom) = (
        left.max(0.0),
        top.max(0.0),
        right.min(window),
        bottom.min(HEIGHT),
    );
    for at in lineage(engine, item).skip(1) {
        if engine.read_by_name(at, "clip") == Value::Bool(true) {
            let (l, t, r, b) = rect(at);
            (left, top, right, bottom) = (left.max(l), top.max(t), right.min(r), bottom.min(b));
        }
    }
    right - left > 0.5 && bottom - top > 0.5
}

/// The press targets the user can reach in the window.
fn reachable_controls(example: &Example) -> Vec<ObjectId> {
    let mut found = Vec::new();
    let mut stack = vec![example.root];
    while let Some(item) = stack.pop() {
        stack.extend(example.engine.children(item));
        if reachable(example, item) {
            found.push(item);
        }
    }
    found
}

/// Where a shell shows the window's connection: an item of its own, or one
/// of the bricks' places for it, by its rank (ConnectionNotice's `rank`): 0
/// the thread's header, 1 a title band or the tabs, 2 a page's own header,
/// 3 the sidebar's footer, 4 Settings' header.
#[derive(Clone, Copy, Debug)]
enum Area {
    Named(&'static str),
    Brick(f64),
}

/// An example, the area its chip is in, and the edit installing it makes.
type PlacedShell = (&'static str, Area, fn(String) -> String);

/// An example, the edit installing it makes, and per state the rank of the
/// area its chip is in.
type RankedShell = (&'static str, fn(String) -> String, [f64; 7]);

/// The terminal example as it was before it placed a chip of its own, as a
/// user's copy may be: the bricks place it.
fn unplaced(shell: String) -> String {
    let start = shell
        .find("                ConnectionNotice {")
        .expect("the terminal example places a ConnectionNotice");
    let close = "\n                }\n";
    let end = start + shell[start..].find(close).unwrap() + close.len();
    format!("{}{}", &shell[..start], &shell[end..])
}

fn placed(shell: String) -> String {
    shell
}

/// A thread open in a project with a script, editors and changes to commit:
/// its header full of controls.
fn open_thread() -> Json {
    serde_json::json!({
        "threadKey": "local:t1",
        "projectTitle": "hal-c2",
        "projectRoot": "/home/user/hal-c2",
        "projectTrusted": true,
        "threadTitle": "The header's controls stay clear",
        "isDraft": false,
        "envMode": "local",
        "envModeLabel": "Local checkout",
        "currentWorkspaceLabel": "Current checkout",
        "envModeHint": "",
        "envModeChangeable": false,
        "startFromOrigin": false,
        "branch": "main",
        "worktreePath": null,
        "git": {
            "isRepo": true,
            "hasWorkingTreeChanges": true,
            "aheadCount": 1,
            "behindCount": 0,
            "hasUpstream": true,
            "pullRequest": null,
        },
        "canOpenPullRequest": false,
        "preferredEditorId": "vscode",
        "editors": [
            {"id": "vscode", "label": "VS Code"},
            {"id": "file-manager", "label": "Files"},
        ],
        "openOverSsh": "",
        "noSshRoute": "",
        "revealLabel": "Show in Files",
        "scripts": [{"id": "test", "name": "Test", "command": "npm test",
                     "icon": "test", "runOnWorktreeCreate": false}],
        "preferredScriptId": "test",
        "environments": [],
        "environmentShown": false,
        "activeEnvironmentId": "local",
        "offline": false,
        "environmentChangeable": false,
        "renameRequestId": 0,
        "branchQuery": "",
        "branches": [],
        "branchesTotal": 0,
        "branchesLoading": false,
        "branchSwitchPending": false,
        "branchChangeable": false,
        "previousWorktree": null,
    })
}

/// The thread list's first snapshot, with nothing in it: until one is in, home
/// has only the connection to show, and shows it in its middle.
fn first_snapshot(engine: &Engine) {
    Bridge::of(engine).publish(
        engine,
        "sidebar",
        serde_json::json!({"projects": [], "scopeProjectKey": ""}),
    );
}

/// The window's connection live, over a thread list with nothing in it.
fn connected(engine: &Engine) {
    first_snapshot(engine);
    connection_live(engine);
}

/// The window's connection live, as ConnectionHealthController publishes it.
/// For a test whose MC sent the threads: [`connected`]'s empty list would
/// take the place of what the shell made of them.
fn connection_live(engine: &Engine) {
    Bridge::of(engine).publish(
        engine,
        "connection",
        serde_json::json!({
            "phase": "connected",
            "state": "connected",
            "status": "Connected",
            "title": "",
            "detail": "",
            "settling": false,
            "traceId": "",
            "canRetry": false,
            "needsPairing": false,
            "pairing": null,
            "pairingError": null,
            "versionWarning": null,
        }),
    );
}

/// The MC slow to answer 20 calls, as SlowRequestsController publishes it.
fn slow_requests(engine: &Engine) {
    let requests: Vec<Json> = (0..20)
        .map(|i| {
            serde_json::json!({
                "id": i.to_string(),
                "method": "orchestration.dispatchCommand",
                "environment": "This computer",
                "started": "12:00:00",
            })
        })
        .collect();
    Bridge::of(engine).publish(
        engine,
        "slowRequests",
        serde_json::json!({
            "title": "Some requests are slow",
            "description": "The MC has not answered these yet.",
            "requests": requests,
        }),
    );
}

/// The chips shown in the window.
fn notices(example: &Example) -> Vec<ObjectId> {
    let engine = &example.engine;
    let mut shown = Vec::new();
    let mut stack = vec![example.root];
    while let Some(item) = stack.pop() {
        stack.extend(engine.children(item));
        if text(engine, item, "objectName") == "connectionNotice" && example.shown(item) {
            shown.push(item);
        }
    }
    shown
}

/// Connected (the test's MC never is), then the MC slow to answer 20 calls:
/// one chip says so, in `area`, over none of the window's controls; every
/// control the user could reach before is still reachable, and the shell's
/// body and centre keep the size they had.
fn chip_shows_in(example: &mut Example, label: &str, width: f64, area: Area) {
    let engine = example.engine.clone();
    connected(&engine);
    // Past the shell's opening animations (the terminal example's sidebar
    // slides to its width), so the sizes below are the settled ones.
    example.advance(1000);
    assert!(
        notices(example).is_empty(),
        "{label} shows no chip while connected"
    );
    let centre = example.centre();
    let body = example.item("shellBody");
    let sizes = |example: &Example| {
        [body, centre].map(|item| (example.width(item), number(&engine, item, "height")))
    };
    let before = sizes(example);
    let controls = reachable_controls(example);

    slow_requests(&engine);
    example.advance(50);
    let shown = notices(example);
    assert_eq!(shown.len(), 1, "{label} shows one chip");
    let notice = shown[0];
    let says = example.texts(notice);
    assert!(
        says.iter().any(|t| t == "20 slow requests"),
        "{label}'s chip says {says:?}"
    );
    assert_eq!(
        sizes(example),
        before,
        "{label}: the shell's body and centre keep their size"
    );
    let lost: Vec<String> = controls
        .iter()
        .filter(|&&item| !reachable(example, item))
        .map(|&item| text(&engine, item, "objectName"))
        .collect();
    assert!(
        lost.is_empty(),
        "{label}: the chip put away controls the user could reach: {lost:?}"
    );

    let (cx, cy) = example.at(notice);
    let (cw, ch) = (example.width(notice), number(&engine, notice, "height"));
    let holder = match area {
        Area::Named(area) => {
            lineage(&engine, notice).find(|&at| text(&engine, at, "objectName") == area)
        }
        Area::Brick(rank) => {
            let has = number(&engine, notice, "rank");
            assert_eq!(
                has, rank,
                "{label}: the chip shows in the bricks' place {has}"
            );
            parent(&engine, notice)
        }
    };
    let holder = holder
        .unwrap_or_else(|| panic!("{label}: the chip at ({cx}, {cy}) is not in its {area:?}"));
    let (ax, ay) = example.at(holder);
    let (aw, ah) = (example.width(holder), number(&engine, holder, "height"));
    assert!(
        ax <= cx && cx + cw <= ax + aw && ay <= cy && cy + ch <= ay + ah,
        "{label}: the chip at ({cx}, {cy}) {cw}x{ch} spills out of its {area:?} at \
         ({ax}, {ay}) {aw}x{ah}"
    );
    assert!(
        cx >= 0.0 && cy >= 0.0 && cx + cw <= width && cy + ch <= HEIGHT,
        "{label}: the chip at ({cx}, {cy}) {cw}x{ch} is in the window"
    );

    let mut under = Vec::new();
    let mut stack = vec![example.root];
    while let Some(item) = stack.pop() {
        stack.extend(engine.children(item));
        if !reachable(example, item)
            // The chip's own button, and what it is laid out in.
            || lineage(&engine, item).any(|at| at == notice)
            || lineage(&engine, notice).any(|at| at == item)
        {
            continue;
        }
        let (x, y) = example.at(item);
        let (w, h) = (example.width(item), number(&engine, item, "height"));
        if x < cx + cw && cx < x + w && y < cy + ch && cy < y + h {
            under.push(format!(
                "{} at ({x}, {y}) {w}x{h}",
                text(&engine, item, "objectName")
            ));
        }
    }
    assert!(
        under.is_empty(),
        "{label}: the chip at ({cx}, {cy}) {cw}x{ch} covers {under:?}"
    );
}

/// The window's status chip ("20 slow requests") sits in a shell's own
/// status area, takes no room of its own and lies over none of the shell's
/// controls: in the area each example places it in, and in the thread's
/// header for DefaultShell and a shell that places none (a copy of the
/// terminal example from before it placed one, as the user's may be).
#[test]
fn the_connection_chip_sits_in_each_shells_status_area() {
    let shells: [PlacedShell; 7] = [
        ("glass", Area::Named("glassTitleBand"), placed),
        ("terminal", Area::Named("statusLine"), placed),
        ("terminal", Area::Brick(0.0), unplaced),
        ("minimal", Area::Brick(0.0), placed),
        ("folders", Area::Brick(0.0), placed),
        ("dashboard", Area::Named("brandPill"), placed),
        (DEFAULT, Area::Brick(0.0), placed),
    ];
    for (name, area, edit) in shells {
        for width in [900.0, 1360.0] {
            let mut example = Example::install_edited(name, width, edit);
            let engine = example.engine.clone();
            Bridge::of(&engine).publish(&engine, "workspace", open_thread());
            chip_shows_in(&mut example, &format!("{name} at {width}"), width, area);
        }
    }
}

/// Before the MC's first word the window says it is connecting once, in the
/// middle of home where its message will be: not in the title band too, and
/// home and the thread list say nothing of their own about waiting.
#[test]
fn home_says_once_that_it_waits_for_the_connection() {
    for width in [900.0, 1360.0] {
        let mut example = Example::install(DEFAULT, width);
        let engine = example.engine.clone();
        let bridge = Bridge::of(&engine);
        bridge.publish(&engine, "route", serde_json::json!({"kind": "home"}));
        bridge.publish(&engine, "sidebar", Json::Null);
        bridge.publish(
            &engine,
            "connection",
            serde_json::json!({
                "phase": "connecting", "state": "connecting", "status": "Connecting",
                "title": "Connecting to leftbook", "detail": "", "settling": false,
                "traceId": "", "canRetry": false, "needsPairing": false, "pairing": null,
                "pairingError": null, "versionWarning": null,
            }),
        );
        example.advance(1000);
        let shown = notices(&example);
        assert_eq!(shown.len(), 1, "one chip at {width}");
        let (cx, cy) = example.at(shown[0]);
        let waits: Vec<String> = example
            .texts(example.root)
            .into_iter()
            .filter(|said| {
                let said = said.to_lowercase();
                ["connecting", "waiting", "loading"]
                    .iter()
                    .any(|word| said.contains(word))
            })
            .collect();
        assert_eq!(waits, ["Connecting"], "what the window says at {width}");

        connected(&engine);
        example.advance(1000);
        assert!(notices(&example).is_empty(), "no chip once connected");
        let home = example.item("homeState");
        assert!(example.shown(home), "home asks what to work on");
        let ((hx, hy), hw) = (example.at(home), example.width(home));
        assert!(
            (cy - hy).abs() < 1.0 && hx <= cx && cx <= hx + hw,
            "the chip was at ({cx}, {cy}) and home's message is at ({hx}, {hy}), {hw} wide"
        );
    }
}

/// The thread's panel open on the first of `kinds`, a tab of each, as
/// PanelController publishes it.
fn open_inspector(engine: &Engine, kinds: &[&str]) {
    open_inspector_on(engine, kinds, kinds[0], 0);
}

/// [`open_inspector`] on the tab `active`, sliding in over `transition_ms`.
fn open_inspector_on(engine: &Engine, kinds: &[&str], active: &str, transition_ms: u64) {
    publish_inspector(engine, kinds, active, transition_ms, true);
}

/// The thread's panel, open or closed, as PanelController publishes it.
fn publish_inspector(
    engine: &Engine,
    kinds: &[&str],
    active: &str,
    transition_ms: u64,
    open: bool,
) {
    let titled: Vec<(&str, &str)> = kinds.iter().map(|&kind| (kind, kind)).collect();
    publish_titled_inspector(engine, &titled, active, transition_ms, open);
}

/// [`publish_inspector`] with a title per tab, as the user renamed them.
fn publish_titled_inspector(
    engine: &Engine,
    titled: &[(&str, &str)],
    active: &str,
    transition_ms: u64,
    open: bool,
) {
    let kinds: Vec<&str> = titled.iter().map(|&(kind, _)| kind).collect();
    let tabs: Vec<Json> = titled
        .iter()
        .map(|(kind, title)| {
            serde_json::json!({"id": kind, "kind": kind, "title": title, "dock": "panel"})
        })
        .collect();
    Bridge::of(engine).publish(
        engine,
        "panel",
        serde_json::json!({
            "threadKey": "local:t1",
            "isOpen": open,
            "transitionMs": transition_ms,
            "activeId": active,
            "floatingDevice": null,
            "tabs": tabs,
            "width": 540,
            "stage": {
                "tabs": [], "panes": [""], "layout": "single", "focusedPane": 0,
                "focus": false, "chatWidth": 0,
            },
            "shownTabs": kinds,
            "detailsOpen": false,
            "details": null,
            "spaceProjectId": "",
            "onWorktree": false,
            "canAdd": {},
            "addReasons": {},
        }),
    );
}

/// The glass example's inspector, open: docked beside the content the chip
/// stays in the toolbar; as a sheet over the content (under 980), which
/// covers the toolbar, the chip is at the end of the sheet's tab row.
#[test]
fn the_glass_chip_stays_in_sight_with_the_inspector_open() {
    for (width, area) in [
        (900.0, Area::Named("glassSheetNotice")),
        (1360.0, Area::Named("glassTitleBand")),
    ] {
        let mut example = Example::install("glass", width);
        let engine = example.engine.clone();
        Bridge::of(&engine).publish(&engine, "workspace", open_thread());
        open_inspector(&engine, &["diff"]);
        example.advance(1000);
        let inspector = example.item("glassInspector");
        assert!(example.shown(inspector), "the inspector is open at {width}");
        assert!(
            example.at(inspector).0 < width,
            "the inspector is in the window at {width}"
        );
        // The room the inspector's tab row leaves at its end for the chip.
        let panel = glass_tab_row(&example);
        let inset = |example: &Example| number(&example.engine, panel, "trailingInset");
        connected(&engine);
        example.advance(50);
        assert_eq!(
            inset(&example),
            0.0,
            "the inspector's tabs keep their room while connected at {width}"
        );
        chip_shows_in(
            &mut example,
            &format!("glass with the inspector open at {width}"),
            width,
            area,
        );
        let room = match area {
            Area::Named("glassSheetNotice") => {
                example.width(example.item("glassSheetNotice")) + 8.0
            }
            _ => 0.0,
        };
        assert_eq!(
            inset(&example),
            room,
            "the inspector's tabs leave room for the chip as a sheet only, at {width}"
        );
    }
}

/// The RightPanel in the glass example's inspector, which leaves the end of
/// its tab row (`trailingInset`) to the sheet's chip.
fn glass_tab_row(example: &Example) -> ObjectId {
    let engine = &example.engine;
    find_where(engine, example.item("glassInspector"), &|obj| {
        engine.find_property(obj, "trailingInset").is_some()
    })
    .expect("the inspector has its RightPanel")
}

/// The glass example's inspector as a sheet (900 wide), settled with enough
/// tabs to scroll on the last, `active`: one chip shows, at the tab row's
/// end, where the user can press it, unclipped, in the sheet and the
/// window; it leaves the row its controls and the active tab in view whole,
/// and covers none of them.
fn sheet_chip_leaves_the_tab_row_its_room(example: &Example, active: &str) {
    let engine = &example.engine;
    let shown = notices(example);
    assert_eq!(shown.len(), 1, "one chip shows");
    let notice = shown[0];
    assert!(
        lineage(engine, notice).any(|at| text(engine, at, "objectName") == "glassSheetNotice"),
        "the chip is at the end of the sheet's tab row, not in the toolbar under the scrim"
    );
    let button =
        find_where(engine, notice, &|obj| presses(engine, obj)).expect("the chip is a button");
    assert!(reachable(example, button), "the user can press the chip");
    let (cx, cy) = example.at(notice);
    let (cw, ch) = (example.width(notice), number(engine, notice, "height"));
    for at in lineage(engine, notice).skip(1) {
        if engine.read_by_name(at, "clip") == Value::Bool(true) {
            let (x, y) = example.at(at);
            let (w, h) = (example.width(at), number(engine, at, "height"));
            assert!(
                cx >= x - 0.5 && cy >= y - 0.5 && cx + cw <= x + w + 0.5 && cy + ch <= y + h + 0.5,
                "the chip at ({cx}, {cy}) {cw}x{ch} is clipped by {} at ({x}, {y}) {w}x{h}",
                text(engine, at, "objectName")
            );
        }
    }
    let sheet = example.item("glassInspector");
    let (sx, _) = example.at(sheet);
    let sheet_end = sx + example.width(sheet);
    let window = number(engine, example.root, "width");
    assert!(
        cx >= sx && cx + cw <= sheet_end && cx + cw <= window && cy >= 0.0,
        "the chip at {cx}..{} is in the sheet at {sx}..{sheet_end} and the window",
        cx + cw
    );
    assert_eq!(
        number(engine, glass_tab_row(example), "trailingInset"),
        cw + 8.0,
        "the tab row leaves the chip its room"
    );
    let tabs = find_where(engine, sheet, &|obj| {
        engine.find_property(obj, "overflowing").is_some()
    })
    .expect("the sheet has its tab row");
    let (tx, _) = example.at(tabs);
    let viewport = example.width(tabs);
    let active = example.item(&format!("panelTab-{active}"));
    assert!(
        viewport >= example.width(active),
        "the tab row has room for the active tab ({}) whole in {viewport}, in a sheet {} \
         wide beside a chip {cw} wide",
        example.width(active),
        example.width(sheet),
    );
    let (ax, _) = example.at(active);
    let active_end = ax + example.width(active);
    assert!(
        ax >= tx - 0.5 && active_end <= tx + viewport + 0.5,
        "the tab row scrolls the active tab, at {ax}..{active_end}, into its view at \
         {tx}..{}",
        tx + viewport
    );
    let mut controls = vec!["panelAdd", "panelMaximize"];
    if engine.read_by_name(tabs, "overflowing").to_boolean() {
        controls.extend(["panelScrollLeft", "panelScrollRight"]);
    }
    for name in controls {
        let control = example.item(name);
        let (x, _) = example.at(control);
        let end = x + example.width(control);
        assert!(
            example.shown(control) && x >= tx + viewport && end <= cx && end <= sheet_end,
            "{name} at {x}..{end} shows between the tabs (to {}) and the chip (at {cx})",
            tx + viewport
        );
    }
}

/// The glass example's inspector as a sheet (900 wide) with enough tabs to
/// scroll, on the last, while the thread's computer, with a long label, is
/// offline: the chip at the tab row's end, its widest, leaves the row its
/// controls and the active tab in view whole, and covers none of them.
#[test]
fn the_glass_sheet_chip_leaves_the_tab_row_its_room() {
    let width = 900.0;
    let mut example = Example::install("glass", width);
    let engine = example.engine.clone();
    Bridge::of(&engine).publish(&engine, "workspace", open_thread());
    let kinds = ["diff", "files", "browser", "terminal", "notes"];
    open_inspector_on(&engine, &kinds, "notes", 0);
    connected(&engine);
    let label = "The build server in the basement rack, behind the long hallway";
    Bridge::of(&engine).publish(
        &engine,
        "threadComputer",
        serde_json::json!({
            "kind": "offline",
            "environmentId": "env-basement",
            "title": format!("{label} is offline"),
            "detail": "",
            "canReconnect": true,
            "canDisconnect": true,
        }),
    );
    example.advance(1000);
    sheet_chip_leaves_the_tab_row_its_room(&example, "notes");
}

/// The glass example's inspector as a sheet (900 wide), its shown tab
/// renamed to something long, while the MC is slow: the tab row has no room
/// for the chip's word, so the chip shows as its icon at the row's end,
/// where the user can still press it, rather than in the toolbar the sheet's
/// scrim puts out of reach.
#[test]
fn the_glass_sheet_chip_stays_reachable_beside_a_long_tab() {
    let width = 900.0;
    let mut example = Example::install("glass", width);
    let engine = example.engine.clone();
    Bridge::of(&engine).publish(&engine, "workspace", open_thread());
    let titled = [
        ("diff", "diff"),
        ("files", "files"),
        ("browser", "browser"),
        ("terminal", "terminal"),
        (
            "notes",
            "Notes on why the reconnect flow keeps the old socket open",
        ),
    ];
    publish_titled_inspector(&engine, &titled, "notes", 0, true);
    connected(&engine);
    slow_requests(&engine);
    example.advance(1000);
    sheet_chip_leaves_the_tab_row_its_room(&example, "notes");
}

/// The glass example 640 wide at 207% (eight steps of zoom in), the list
/// put away and the inspector a sheet on a long tab, while the MC is slow:
/// the sheet leaves no room for the chip beside the whole tab, and the
/// toolbar is under its scrim, so the chip shows as its icon at the tab
/// row's end, where the user can press it.
#[test]
fn the_glass_sheet_chip_stays_reachable_in_a_zoomed_window() {
    let width = 640.0;
    let mut example = Example::install("glass", width);
    let engine = example.engine.clone();
    Bridge::of(&engine).publish(&engine, "workspace", open_thread());
    Bridge::of(&engine).publish(
        &engine,
        "layout",
        serde_json::json!({
            "sidebarCollapsed": true,
            "sidebarWidth": 256,
            "sidebarMode": "full",
            "sidebarOverlay": true,
            "contentMinimumWidth": 480,
            "zoom": 1.2_f64.powi(4),
        }),
    );
    let titled = [
        ("diff", "diff"),
        (
            "notes",
            "Notes on why the reconnect flow keeps the old socket open",
        ),
    ];
    publish_titled_inspector(&engine, &titled, "notes", 0, true);
    connected(&engine);
    slow_requests(&engine);
    example.advance(1000);
    let shown = notices(&example);
    assert_eq!(shown.len(), 1, "one chip shows");
    let notice = shown[0];
    assert!(
        lineage(&engine, notice).any(|at| text(&engine, at, "objectName") == "glassSheetNotice"),
        "the chip is at the end of the sheet's tab row, not in the toolbar under the scrim"
    );
    let button =
        find_where(&engine, notice, &|obj| presses(&engine, obj)).expect("the chip is a button");
    assert!(reachable(&example, button), "the user can press the chip");
}

/// The glass example's chip in its toolbar, `frame` frames into a slide:
/// the user can press it, so no overlay's scrim lies over the toolbar.
fn toolbar_chip_in_reach(example: &Example, notice: ObjectId, frame: usize) {
    let engine = &example.engine;
    assert!(
        lineage(engine, notice).any(|at| text(engine, at, "objectName") == "glassTitleBand"),
        "the chip is in the toolbar, the sheet's tab row or the list's band, {frame} \
         frames into the slide"
    );
    let button =
        find_where(engine, notice, &|obj| presses(engine, obj)).expect("the chip is a button");
    assert!(
        reachable(example, button),
        "the toolbar's chip is out of reach under the scrim {frame} frames into the slide"
    );
}

/// The glass example's inspector sliding in as a sheet (900 wide) while the
/// MC is slow, and out again: one chip all the way, in the sheet's tab row
/// from the moment the sheet's scrim puts the toolbar out of reach, kept to
/// the window's edge while the sheet slides, and back to the toolbar once
/// the sheet has slid off it; the tab row keeps room at its end only on the
/// frames the chip is there.
#[test]
fn the_glass_chip_stays_reachable_while_the_sheet_slides() {
    let width = 900.0;
    let mut example = Example::install("glass", width);
    let engine = example.engine.clone();
    Bridge::of(&engine).publish(&engine, "workspace", open_thread());
    connected(&engine);
    slow_requests(&engine);
    example.advance(1000);
    let sheet = example.item("glassInspector");
    let sheet_notice = example.item("glassSheetNotice");
    let tab_row = glass_tab_row(&example);
    let slide = |example: &mut Example, open: bool| {
        let mut places = vec![!open];
        for frame in 0..40 {
            example.advance(16);
            let shown = notices(example);
            assert_eq!(
                shown.len(),
                1,
                "one chip shows {frame} frames into the slide"
            );
            let notice = shown[0];
            let in_sheet = lineage(&engine, notice).any(|at| at == sheet_notice);
            if !in_sheet {
                toolbar_chip_in_reach(example, notice, frame);
            }
            let (x, y) = example.at(notice);
            let end = x + example.width(notice);
            assert!(
                x >= 0.0 && end <= width && y >= 0.0,
                "the chip at {x}..{end} is in the window {frame} frames into the slide"
            );
            let inset = number(&engine, tab_row, "trailingInset");
            let room = if in_sheet {
                example.width(sheet_notice) + 8.0
            } else {
                0.0
            };
            assert_eq!(
                inset, room,
                "the tab row keeps room for the chip only while it shows there, {frame} \
                 frames into the slide (the chip in the sheet: {in_sheet})"
            );
            if !in_sheet && example.visible(sheet) {
                let edge = example.at(sheet).0;
                assert!(
                    end <= edge + 0.5,
                    "the toolbar's chip at {x}..{end} is not under the sheet at {edge}, \
                     {frame} frames into the slide"
                );
            }
            if places.last() != Some(&in_sheet) {
                places.push(in_sheet);
            }
        }
        assert_eq!(
            places,
            [!open, open],
            "the chip moves once, between the toolbar and the sheet"
        );
    };
    open_inspector_on(&engine, &["diff"], "diff", 400);
    slide(&mut example, true);
    publish_inspector(&engine, &["diff"], "diff", 400, false);
    slide(&mut example, false);
}

/// The glass example 640 wide, its list over the content while the MC is
/// slow: the chip is in the list's band, where the user can press it, not
/// in the toolbar under the scrim.
#[test]
fn the_glass_chip_stays_reachable_with_the_sidebar_over_the_content() {
    let width = 640.0;
    let mut example = Example::install("glass", width);
    let engine = example.engine.clone();
    Bridge::of(&engine).publish(&engine, "workspace", open_thread());
    let navigation = example.item("glassNavigation");
    // The list asked for, as LayoutController publishes it.
    Bridge::of(&engine).publish(
        &engine,
        "layout",
        serde_json::json!({
            "sidebarCollapsed": false,
            "sidebarWidth": 256,
            "sidebarMode": "full",
            "sidebarOverlay": true,
            "contentMinimumWidth": 480,
            "zoom": 1.0,
        }),
    );
    example.advance(1000);
    assert!(
        example.shown(navigation) && example.at(navigation).0 >= 0.0,
        "the list lies over the content: shown {}, at {:?}, {} wide, layout {:?}",
        example.shown(navigation),
        example.at(navigation),
        example.width(navigation),
        Bridge::of(&engine).published(&engine, "layout")
    );
    connected(&engine);
    slow_requests(&engine);
    example.advance(50);
    let shown = notices(&example);
    assert_eq!(shown.len(), 1, "one chip shows");
    let notice = shown[0];
    assert!(
        lineage(&engine, notice).any(|at| text(&engine, at, "objectName") == "glassSidebarNotice"),
        "the chip is in the list's band"
    );
    let button =
        find_where(&engine, notice, &|obj| presses(&engine, obj)).expect("the chip is a button");
    assert!(reachable(&example, button), "the user can press the chip");
    let (x, _) = example.at(notice);
    let end = x + example.width(notice);
    let list_end = example.at(navigation).0 + example.width(navigation);
    let toggle = example.item("glassSidebarToggle");
    let toggle_end = example.at(toggle).0 + example.width(toggle);
    assert!(
        x >= toggle_end && end <= list_end,
        "the chip at {x}..{end} sits between the list's toggle (to {toggle_end}) and its \
         edge ({list_end})"
    );
}

/// The thread list as LayoutController publishes it for a 640-wide window:
/// over the content, open or put away.
fn publish_overlay_list(engine: &Engine, open: bool) {
    Bridge::of(engine).publish(
        engine,
        "layout",
        serde_json::json!({
            "sidebarCollapsed": !open,
            "sidebarWidth": 256,
            "sidebarMode": "full",
            "sidebarOverlay": true,
            "contentMinimumWidth": 480,
            "zoom": 1.0,
        }),
    );
}

/// The glass example 640 wide while the MC is slow, its list sliding in
/// over the content and out again, frame by frame: one chip all the way,
/// never in the toolbar while the list's scrim lies over it; in the list's
/// band while the list is asked for, and back in the toolbar once it is put
/// away.
#[test]
fn the_glass_chip_stays_reachable_while_the_list_slides() {
    let width = 640.0;
    let mut example = Example::install("glass", width);
    let engine = example.engine.clone();
    Bridge::of(&engine).publish(&engine, "workspace", open_thread());
    publish_overlay_list(&engine, false);
    connected(&engine);
    slow_requests(&engine);
    example.advance(1000);
    let band = example.item("glassSidebarNotice");
    let in_band = |example: &Example| {
        let shown = notices(example);
        shown.len() == 1 && lineage(&example.engine, shown[0]).any(|at| at == band)
    };
    assert!(!in_band(&example), "the chip starts in the toolbar");
    for open in [true, false] {
        publish_overlay_list(&engine, open);
        let mut places = vec![!open];
        for frame in 0..30 {
            example.advance(16);
            let shown = notices(&example);
            assert_eq!(
                shown.len(),
                1,
                "one chip shows {frame} frames into the list's slide (open: {open})"
            );
            let here = in_band(&example);
            if !here {
                toolbar_chip_in_reach(&example, shown[0], frame);
            }
            if places.last() != Some(&here) {
                places.push(here);
            }
        }
        assert_eq!(
            places,
            [!open, open],
            "the chip moves once, between the toolbar and the list's band"
        );
    }
}

/// The thread header's controls, left to right, that a window shows on
/// Linux: the terminal, details and panel toggles, then the window's buttons
/// in its corner over the header's end.
const HEADER_CONTROLS: [&str; 4] = [
    "terminalToggle",
    "threadDetailsToggle",
    "panelToggle",
    "windowButtons",
];

/// DefaultShell in narrow windows, a thread with a short title open in a
/// project of the MC's (so the terminal, details and panel toggles and the
/// window's buttons all show), while the thread's computer, with a long
/// label, is unreachable: with the thread's environment offline (the header
/// says "Offline" beside the title) and online, the chip in the header ends
/// before the first of the controls, and each control is whole in the
/// header, before the next one, where the user can press it. The chip
/// elides, or gives its place up, rather than cover or push them out.
#[test]
fn the_thread_header_chip_leaves_the_header_its_controls() {
    use crate::workspace::{project, shell_frame, thread};
    let label = "The build server in the basement rack, behind the long hallway";
    for offline in [true, false] {
        let state = if offline { "offline" } else { "online" };
        // The widths the chip is in the header at, at least one of them.
        let mut in_header = Vec::new();
        for width in [640.0, 760.0, 900.0] {
            let mc = Rc::new(FakeMc::default());
            // A frameless window, so the header's corner carries the window's
            // buttons too.
            let mut example = Example::install_with(
                DEFAULT,
                width,
                Some(mc.clone()),
                |shell| shell,
                &[("theme.json", r#"{"window":{"frameless":true}}"#)],
            );
            let engine = example.engine.clone();
            let mut short = thread("t1", "main", None);
            short[3]["title"] = "Fix".into();
            mc.frame(
                &engine,
                "shell",
                "",
                shell_frame(vec![project(serde_json::json!({})), short]),
            );
            Bridge::of(&engine).dispatch(
                &engine,
                "thread.open",
                serde_json::json!({"key": "env-1:t1"}),
            );
            example.advance(1000);
            if offline {
                mc.frame(
                    &engine,
                    "shell",
                    "",
                    serde_json::json!({"t": "shell.mc", "mc": "a", "online": false}),
                );
            }
            connection_live(&engine);
            Bridge::of(&engine).publish(
                &engine,
                "threadComputer",
                serde_json::json!({
                    "kind": state,
                    "environmentId": "env-1",
                    "title": format!("{label} is {state}"),
                    "detail": "",
                    "canReconnect": true,
                    "canDisconnect": true,
                }),
            );
            example.advance(50);
            let at = format!("{state} at {width}");
            assert_eq!(
                example.shown(example.item("offlineLabel")),
                offline,
                "the header says Offline only while it is, {at}"
            );
            let shown = notices(&example);
            assert_eq!(shown.len(), 1, "one chip shows, {at}");
            let chip = shown[0];
            assert_eq!(
                text(&engine, chip, "source"),
                "computer",
                "the chip is the computer's, {at}"
            );
            let toggle = example.item("threadDetailsToggle");
            let header = lineage(&engine, toggle)
                .find(|&at| engine.find_property(at, "tight").is_some())
                .expect("the toggle is in the thread's header");
            let (hx, _) = example.at(header);
            let header_end = hx + example.width(header);
            let span = |item: ObjectId| {
                let (x, _) = example.at(item);
                (x, x + example.width(item))
            };
            let mut before = if lineage(&engine, chip).any(|at| at == header) {
                let (x, end) = span(chip);
                if offline {
                    let (_, said) = span(example.item("offlineLabel"));
                    assert!(
                        said <= x + 0.5,
                        "the chip at {x}..{end} is clear of Offline, ending at {said}, {at}"
                    );
                }
                in_header.push(width);
                Some(("the chip", end))
            } else {
                // No room in the header for the chip's least: it is in its
                // next place, and the controls have the header.
                None
            };
            // The layout's own, not the welcome's, which has its buttons too.
            let layout = lineage(&engine, toggle)
                .find(|&at| engine.find_property(at, "windowButtonsInset").is_some())
                .expect("the toggle is in the layout");
            for name in HEADER_CONTROLS {
                let item = find_under(&engine, layout, name)
                    .unwrap_or_else(|| panic!("the layout has no {name}"));
                let (x, end) = span(item);
                assert!(
                    example.shown(item) && on_screen(&example, item),
                    "{name} shows, {at}"
                );
                assert!(
                    x >= hx && end <= header_end + 0.5,
                    "{name} at {x}..{end} is in the header ({hx}..{header_end}), {at}"
                );
                if let Some((left, left_end)) = before {
                    assert!(
                        left_end <= x + 0.5,
                        "{left}, ending at {left_end}, leaves {name} at {x}..{end} clear, {at}"
                    );
                }
                before = Some((name, end));
            }
        }
        assert!(
            !in_header.is_empty(),
            "{state}, the chip is in the header at one of the widths at least"
        );
        eprintln!("{state}: the chip is in the header at {in_header:?}");
    }
}

/// The chip's popover, opened with the MC slow to answer: as a click on
/// the chip opens it, without moving the keys (on macOS a click does not
/// focus a button).
fn open_popover(example: &mut Example) -> ObjectId {
    let engine = example.engine.clone();
    connected(&engine);
    slow_requests(&engine);
    example.advance(50);
    let shown = notices(example);
    assert_eq!(shown.len(), 1, "one chip shows");
    engine
        .write_by_name(shown[0], "open", Value::Bool(true))
        .unwrap();
    example.advance(300);
    // Each chip has its own; the one shown's.
    let panel =
        find_under(&engine, shown[0], "connectionNoticePanel").expect("the chip has its popover");
    assert!(
        engine.read_by_name(panel, "opened").to_boolean(),
        "the chip's popover opens"
    );
    panel
}

/// `item`'s corners in the window, its scale included.
fn corners(engine: &Engine, item: ObjectId) -> ((f64, f64), (f64, f64)) {
    let map = |x: f64, y: f64| match engine.invoke_by_name(
        item,
        "mapToItem",
        &[Value::Null, Value::Real(x), Value::Real(y)],
    ) {
        Ok(Value::Point(p)) => (p.x, p.y),
        other => panic!("a point: {other:?}"),
    };
    (
        map(0.0, 0.0),
        map(
            number(engine, item, "width"),
            number(engine, item, "height"),
        ),
    )
}

/// At 144% in a window 640 wide the chip's popover, zoomed with the app,
/// stays inside the window rather than running past its edges.
#[test]
fn the_connection_popover_fits_a_zoomed_window() {
    let width = 640.0;
    let mut example = Example::install(DEFAULT, width);
    let engine = example.engine.clone();
    Bridge::of(&engine).publish(&engine, "workspace", open_thread());
    Bridge::of(&engine).publish(
        &engine,
        "layout",
        serde_json::json!({
            "sidebarCollapsed": true,
            "sidebarWidth": 256,
            "sidebarMode": "full",
            "sidebarOverlay": false,
            "contentMinimumWidth": 480,
            "zoom": 1.44,
        }),
    );
    example.advance(1000);
    let panel = open_popover(&mut example);
    assert_eq!(number(&engine, panel, "scale"), 1.44, "the popover zooms");
    let surface = match engine.read_by_name(panel, "background") {
        Value::Object(surface) => surface,
        other => panic!("the popover's surface: {other:?}"),
    };
    let ((left, top), (right, bottom)) = corners(&engine, surface);
    assert!(
        left >= 0.0 && top >= 0.0 && right <= width && bottom <= HEIGHT,
        "the zoomed popover at ({left}, {top})–({right}, {bottom}) is in a window {width}x{HEIGHT}"
    );
}

/// The popover takes the keys when it opens, so Escape closes it while
/// another control (the composer, say) had them.
#[test]
fn escape_closes_the_connection_popover() {
    let mut example = Example::install(DEFAULT, 1360.0);
    let engine = example.engine.clone();
    Bridge::of(&engine).publish(&engine, "workspace", open_thread());
    example.advance(1000);
    // The keys somewhere in the window, as the composer has them.
    let elsewhere = reachable_controls(&example)
        .into_iter()
        .find(|&item| text(&engine, item, "objectName") != "connectionNoticeButton")
        .expect("the window has a control");
    engine
        .invoke_by_name(elsewhere, "forceActiveFocus", &[])
        .expect("focus");
    example.advance(0);
    assert!(
        engine.read_by_name(elsewhere, "activeFocus").to_boolean(),
        "{} has the keys",
        text(&engine, elsewhere, "objectName")
    );
    let panel = open_popover(&mut example);
    example.window.key(&KeyEvent::press(qt::KEY_ESCAPE));
    example.advance(300);
    assert!(
        !engine.read_by_name(panel, "opened").to_boolean(),
        "Escape closes the popover"
    );
}

/// With no thread's header on screen (home, Settings, the pull requests,
/// usage, a Space, the thread list put away) the chip is in another area the
/// shell already has: DefaultShell's title band, the minimal example's title
/// bar, a Space's title line, and for a shell with no title band (the
/// user's copy of the terminal example) the page's own header or Settings'.
/// Never a corner over the window's content.
#[test]
fn the_connection_chip_has_a_place_without_a_thread() {
    let home = serde_json::json!({"kind": "home"});
    let settings = serde_json::json!({"kind": "settings", "section": "general"});
    let pull_requests = serde_json::json!({"kind": "pullRequests"});
    let usage = serde_json::json!({"kind": "usage"});
    let space = serde_json::json!({"kind": "space"});
    let states: [(&str, &Json, bool); 7] = [
        ("home", &home, false),
        ("Settings", &settings, false),
        ("the pull requests", &pull_requests, false),
        ("usage", &usage, false),
        ("a Space", &space, false),
        ("home with the thread list put away", &home, true),
        (
            "the pull requests with the thread list put away",
            &pull_requests,
            true,
        ),
    ];
    let shells: [RankedShell; 3] = [
        (DEFAULT, placed, [1.0; 7]),
        ("minimal", placed, [1.0; 7]),
        ("terminal", unplaced, [2.0, 4.0, 2.0, 2.0, 1.0, 2.0, 2.0]),
    ];
    let width = 1360.0;
    for (name, edit, ranks) in shells {
        for ((state, route, collapsed), rank) in states.iter().zip(ranks) {
            let mut example = Example::install_edited(name, width, edit);
            let engine = example.engine.clone();
            Bridge::of(&engine).publish(&engine, "route", (*route).clone());
            if *collapsed {
                Bridge::of(&engine).publish(
                    &engine,
                    "layout",
                    serde_json::json!({
                        "sidebarCollapsed": true,
                        "sidebarWidth": 256,
                        "sidebarMode": "full",
                        "sidebarOverlay": false,
                        "contentMinimumWidth": 480,
                        "zoom": 1.0,
                    }),
                );
            }
            // The thread list's animation done before the sizes are taken.
            example.advance(1000);
            chip_shows_in(
                &mut example,
                &format!("{name} on {state}"),
                width,
                Area::Brick(rank),
            );
        }
    }
}

/// DefaultShell on home, the thread list put away, in a window 640 wide at
/// 500%, while the MC is slow: the title band has no room for the chip
/// beside the window's buttons, so the chip shows under home's message, in
/// the window, not past the window's left edge.
#[test]
fn the_title_band_chip_stays_in_a_zoomed_window() {
    let width = 640.0;
    let mut example = Example::install(DEFAULT, width);
    let engine = example.engine.clone();
    Bridge::of(&engine).publish(&engine, "route", serde_json::json!({"kind": "home"}));
    Bridge::of(&engine).publish(
        &engine,
        "layout",
        serde_json::json!({
            "sidebarCollapsed": true,
            "sidebarWidth": 256,
            "sidebarMode": "full",
            "sidebarOverlay": false,
            "contentMinimumWidth": 480,
            "zoom": 5.0,
        }),
    );
    connected(&engine);
    slow_requests(&engine);
    example.advance(1000);
    let band = example.item("chromeBand");
    assert!(example.shown(band), "home is under the title band");
    let shown = notices(&example);
    assert_eq!(shown.len(), 1, "one chip shows");
    let notice = shown[0];
    let ((x, _), (end, _)) = corners(&engine, notice);
    assert!(
        x >= -0.5 && end <= width + 0.5,
        "the chip at {x}..{end} (rank {}) is in the window",
        number(&engine, notice, "rank")
    );
}

/// DefaultShell on home, the pull requests, usage and flows, the thread list
/// put away, in a window 640 wide at 500%, while the MC is slow: the title
/// band has no room for the chip, so it is in the page's own header, capped
/// to the room that header leaves (its icon alone where that is less than
/// its word's), and in the window.
#[test]
fn the_page_header_chip_stays_in_a_zoomed_window() {
    let width = 640.0;
    // Every page's, to see them all at once.
    let mut outside = Vec::new();
    for kind in ["home", "pullRequests", "usage", "flows"] {
        let mut example = Example::install(DEFAULT, width);
        let engine = example.engine.clone();
        Bridge::of(&engine).publish(&engine, "route", serde_json::json!({"kind": kind}));
        Bridge::of(&engine).publish(
            &engine,
            "layout",
            serde_json::json!({
                "sidebarCollapsed": true,
                "sidebarWidth": 256,
                "sidebarMode": "full",
                "sidebarOverlay": false,
                "contentMinimumWidth": 480,
                "zoom": 5.0,
            }),
        );
        connected(&engine);
        slow_requests(&engine);
        example.advance(1000);
        let shown = notices(&example);
        assert_eq!(shown.len(), 1, "one chip shows on {kind}");
        let notice = shown[0];
        assert_eq!(
            number(&engine, notice, "rank"),
            2.0,
            "on {kind} the chip is in the page's header"
        );
        // The chip, its button and its word, where it says one.
        let parts = ["connectionNoticeButton", "connectionNoticeStatus"]
            .map(|name| find_under(&engine, notice, name).filter(|&item| example.shown(item)));
        for item in std::iter::once(notice).chain(parts.into_iter().flatten()) {
            let ((x, _), (end, _)) = corners(&engine, item);
            if x < -0.5 || end > width + 0.5 {
                outside.push(format!(
                    "on {kind} {} at {x}..{end}",
                    text(&engine, item, "objectName")
                ));
            }
        }
    }
    assert!(
        outside.is_empty(),
        "the chip runs out of the window: {outside:?}"
    );
}

#[test]
fn the_calm_examples_sidebars_open_and_close_at_once() {
    for name in ["minimal", "terminal"] {
        let mut example = Example::install(name, 1400.0);
        let sidebar = example.sidebar();
        let open = example.width(sidebar);
        assert!(open > 0.0, "{name}'s sidebar shows");
        // Whether or not the system asks for less motion.
        for reduced in [false, true] {
            example.reduce_motion(reduced);
            example.toggle_sidebar();
            example.advance(16);
            assert!(!example.shown(sidebar), "{name}'s sidebar snaps shut");
            example.toggle_sidebar();
            example.advance(16);
            assert!(example.shown(sidebar), "{name}'s sidebar snaps open");
            assert_eq!(example.width(sidebar), open);
        }
    }
}

#[test]
fn the_dashboard_drawer_and_sidebar_snap_under_reduce_motion() {
    let mut example = Example::install("dashboard", 1400.0);
    let engine = example.engine.clone();
    let root = example.root;
    let drawer = example.item("drawer");
    let slot = |example: &Example| number(&example.engine, example.root, "sidebarSlot");
    let open = slot(&example);
    assert!(open > 0.0);

    // Moving: a frame in, the sidebar is part way and the drawer not yet
    // all there.
    example.toggle_sidebar();
    engine
        .write_by_name(root, "drawerOpen", Value::Bool(true))
        .unwrap();
    example.advance(16);
    assert!(slot(&example) > 0.0 && slot(&example) < open);
    assert!(number(&engine, drawer, "opacity") < 1.0);
    example.advance(1_000);
    example.toggle_sidebar();
    engine
        .write_by_name(root, "drawerOpen", Value::Bool(false))
        .unwrap();
    example.advance(1_000);
    assert_eq!(slot(&example), open);
    assert!(!example.shown(drawer));

    // Less motion: both land on the first frame, each way.
    example.reduce_motion(true);
    example.toggle_sidebar();
    engine
        .write_by_name(root, "drawerOpen", Value::Bool(true))
        .unwrap();
    example.advance(16);
    assert_eq!(slot(&example), 0.0, "the sidebar snaps shut");
    assert_eq!(
        number(&engine, drawer, "opacity"),
        1.0,
        "the drawer is there"
    );
    example.toggle_sidebar();
    engine
        .write_by_name(root, "drawerOpen", Value::Bool(false))
        .unwrap();
    example.advance(16);
    assert_eq!(slot(&example), open, "the sidebar snaps open");
    assert!(!example.shown(drawer), "the drawer is gone");
}

/// The dashboard's cat, from its loader.
fn cat(example: &Example) -> ObjectId {
    let Value::Object(cat) = example
        .engine
        .read_by_name(example.item("mascotCat"), "item")
    else {
        panic!("the cat's loader has an item");
    };
    cat
}

/// What the dashboard's cat painted last.
macro_rules! cat_painting {
    ($example:expr) => {
        $example
            .window
            .painted(cat(&$example))
            .expect("the cat paints")
    };
}

/// The drawer's clock Timer is running.
fn clock_runs(example: &Example) -> bool {
    let clock = example.item("drawerClock");
    example
        .engine
        .running_timers()
        .iter()
        .any(|t| t.object == clock)
}

#[test]
fn the_dashboard_drawer_paints_nothing_once_it_has_settled() {
    let mut example = Example::install("dashboard", 1400.0);
    let engine = example.engine.clone();
    let root = example.root;
    // How many animations run a frame after the drawer opens or shuts.
    let open = |example: &mut Example, open: bool| {
        engine
            .write_by_name(example.root, "drawerOpen", Value::Bool(open))
            .unwrap();
        example.advance(16);
        ljos_quick::running_animation_count(&engine)
    };
    assert!(!clock_runs(&example), "no clock while the drawer is shut");

    // Open, the cards rise and the cat plays once; then nothing moves.
    let first = open(&mut example, true);
    assert!(clock_runs(&example));
    example.advance(5_000);
    assert_eq!(ljos_quick::running_animation_count(&engine), 0);
    let resting = cat_painting!(example);
    let clock = example.texts(example.item("clockCard"));
    for _ in 0..10 {
        example.advance(1_000);
        assert_eq!(ljos_quick::running_animation_count(&engine), 0);
        assert!(
            std::sync::Arc::ptr_eq(&resting, &cat_painting!(example)),
            "the cat rests on its last frame"
        );
    }
    assert_eq!(example.texts(example.item("clockCard")), clock);
    // The clock wakes at the minute's turn, not each second.
    assert!(number(&engine, example.item("drawerClock"), "interval") > 10_000.0);

    // Opened again, the cards are already in place: only the drawer's own
    // fade and fall run, not the cards' rise.
    open(&mut example, false);
    example.advance(1_000);
    let again = open(&mut example, true);
    assert!(
        again < first,
        "{again} animations on reopening, {first} on the first"
    );
    example.advance(5_000);

    // A hidden window keeps no clock, and catches up when shown.
    engine
        .write_by_name(root, "visible", Value::Bool(false))
        .unwrap();
    example.window.settle().unwrap();
    assert!(!clock_runs(&example), "no clock while the window is hidden");
    example.advance(120_000);
    engine
        .write_by_name(root, "visible", Value::Bool(true))
        .unwrap();
    example.advance(16);
    assert!(clock_runs(&example));
    assert_ne!(
        example.texts(example.item("clockCard")),
        clock,
        "the clock caught up"
    );
}

#[test]
fn the_dashboard_cat_shows_its_still_frame_under_reduce_motion() {
    let mut example = Example::install("dashboard", 1400.0);
    example.reduce_motion(true);
    example
        .engine
        .write_by_name(example.root, "drawerOpen", Value::Bool(true))
        .unwrap();
    example.window.settle().unwrap();
    let resting = cat_painting!(example);
    example.advance(5_000);
    assert!(
        std::sync::Arc::ptr_eq(&resting, &cat_painting!(example)),
        "the cat does not play"
    );
    assert_eq!(ljos_quick::running_animation_count(&example.engine), 0);
}

/// Every name in the accessibility tree, depth first.
fn accessible_names(node: &ljos::testing::AccessibleNode, into: &mut Vec<String>) {
    into.push(node.name.clone());
    for child in &node.children {
        accessible_names(child, into);
    }
}

#[test]
fn the_terminal_status_line_reads_out_and_keeps_no_clock_while_hidden() {
    let mut example = Example::install("terminal", 1360.0);
    let engine = example.engine.clone();
    let root = example.root;
    let clock = example.item("statusClock");
    let clock_runs = |engine: &Engine| engine.running_timers().iter().any(|t| t.object == clock);
    assert!(!clock_runs(&engine), "no clock unless the shell shows one");

    engine
        .write_by_name(root, "showClock", Value::Bool(true))
        .unwrap();
    example.window.settle().unwrap();
    assert!(clock_runs(&engine), "the shown clock ticks");

    // The pieces are read as words: the clock as hours and minutes, the
    // prompt's decorations not at all.
    example.window.set_accessibility_active(true).unwrap();
    let mut names = Vec::new();
    accessible_names(&example.window.accessibility_tree(), &mut names);
    let clock_like = |name: &String, parts: usize| {
        let pieces: Vec<&str> = name.split(':').collect();
        pieces.len() == parts
            && pieces
                .iter()
                .all(|p| p.len() == 2 && p.chars().all(|c| c.is_ascii_digit()))
    };
    assert!(
        names.iter().any(|n| clock_like(n, 2)),
        "the clock reads as HH:mm in {names:?}"
    );
    assert!(
        !names.iter().any(|n| clock_like(n, 3)),
        "not to the second in {names:?}"
    );
    for decoration in ["❯", "on"] {
        assert!(
            !names.iter().any(|n| n == decoration),
            "{decoration:?} is not read out"
        );
    }
    example.window.set_accessibility_active(false).unwrap();

    // A hidden window keeps no clock.
    engine
        .write_by_name(root, "visible", Value::Bool(false))
        .unwrap();
    example.window.settle().unwrap();
    assert!(!clock_runs(&engine), "no clock while the window is hidden");
    engine
        .write_by_name(root, "visible", Value::Bool(true))
        .unwrap();
    example.window.settle().unwrap();
    assert!(clock_runs(&engine));

    // Under Increase Contrast the rules between the bands are drawn in full.
    let rule = |engine: &Engine| {
        engine
            .to_js_string(&engine.read_by_name(root, "rule"))
            .to_string()
    };
    let quiet = rule(&engine);
    ljos::testing::update_system_prefs(&engine, |p| p.contrast = ljos::testing::Contrast::High);
    example.window.settle().unwrap();
    let loud = rule(&engine);
    assert_ne!(quiet, loud, "the rules change under Increase Contrast");
    assert_eq!(
        loud,
        engine
            .to_js_string(&engine.read_by_name(root, "dim"))
            .to_string(),
        "they take the secondary text's colour, opaque"
    );
}

/// The checkout's status as the MC sends it: `files` changed files under
/// `changed` (the MC can say it changes without listing them), and
/// `ahead`/`behind` its upstream.
fn checkout(branch: &str, changed: bool, files: usize, ahead: i64, behind: i64) -> Json {
    let files: Vec<Json> = (0..files)
        .map(|i| serde_json::json!({"path": format!("f{i}.rs"), "insertions": 1, "deletions": 0}))
        .collect();
    serde_json::json!({"t": "vcs", "event": {"_tag": "snapshot",
        "local": {"isRepo": true, "refName": branch, "hasWorkingTreeChanges": changed,
                  "workingTree": {"files": files, "insertions": 0, "deletions": 0}},
        "remote": {"hasUpstream": true, "aheadCount": ahead, "behindCount": behind}}})
}

/// A clean "feature" 2 ahead of and 4 behind the upstream the MC names.
fn named(upstream: &str) -> Json {
    let mut status = checkout("feature", false, 0, 2, 4);
    status["event"]["remote"]["upstreamRef"] = upstream.into();
    status
}

#[test]
fn the_dashboard_names_the_upstream_beside_its_counts() {
    use crate::workspace::{project, shell_frame, thread};

    for width in [1400.0, 640.0] {
        let mc = Rc::new(FakeMc::default());
        let mut example = Example::install_on("dashboard", width, Some(mc.clone()));
        let engine = example.engine.clone();
        mc.frame(
            &engine,
            "shell",
            "",
            shell_frame(vec![
                project(serde_json::json!({})),
                thread("t1", "main", None),
            ]),
        );
        Bridge::of(&engine).dispatch(
            &engine,
            "thread.open",
            serde_json::json!({"key": "env-1:t1"}),
        );
        engine
            .write_by_name(example.root, "drawerOpen", Value::Bool(true))
            .unwrap();
        let long = format!("origin/{}/tax", "rounding".repeat(12));
        for (status, texts) in [
            (checkout("feature", false, 0, 2, 4), vec!["↑2 ↓4"]),
            (named("main"), vec!["↑2 ↓4", "main"]),
            (named(&long), vec!["↑2 ↓4", &long]),
        ] {
            mc.frame(&engine, "vcs", "env-1", status);
            for _ in 0..30 {
                example.advance(16);
            }
            let chip = example.item("upstreamChip");
            assert!(example.shown(chip), "at {width}");
            // The chip's own `text` is an alias of the one it draws.
            let drawn: Vec<String> = engine
                .children(chip)
                .into_iter()
                .flat_map(|child| example.texts(child))
                .collect();
            assert_eq!(drawn, texts, "at {width}");
            // The counts keep their width; a long name gives up its own.
            let lead = find_under(&engine, chip, "chipLead").expect("the chip's counts");
            if texts.len() == 2 {
                assert_eq!(text(&engine, lead, "text"), "↑2 ↓4", "at {width}");
                let (x, wide) = (example.at(lead).0, example.width(lead));
                assert!(wide >= number(&engine, lead, "implicitWidth"), "at {width}");
                assert!(
                    x + wide <= example.at(chip).0 + example.width(chip),
                    "at {width}"
                );
            }
            let row = parent(&engine, chip).unwrap();
            assert!(
                example.at(chip).0 + example.width(chip)
                    <= example.at(row).0 + example.width(row) + 0.5,
                "at {width}"
            );
        }

        let mut marked = named(MARKED);
        marked["event"]["local"]["refName"] = MARKED.into();
        mc.frame(&engine, "vcs", "env-1", marked);
        for _ in 0..30 {
            example.advance(16);
        }
        for chip in ["branchChip", "upstreamChip"] {
            assert_drawn_as_it_is(&engine, example.item(chip));
        }
    }
}

/// A name git allows for a branch that reads as markup.
const MARKED: &str = "<b>main</b>";

/// The text under `root` that shows `MARKED` draws its every character, tags
/// too: as markup it would be the four letters of "main".
fn assert_drawn_as_it_is(engine: &Engine, root: ObjectId) {
    // A chip's own `text` is an alias of the one it draws.
    let drawn = find_where(engine, root, &|obj| {
        text(engine, obj, "text") == MARKED
            && engine.read_by_name(obj, "contentWidth") != Value::Undefined
    })
    .expect("the name is drawn");
    let wide = |shown: &str| {
        engine
            .write_by_name(drawn, "text", Value::from(shown))
            .unwrap();
        number(engine, drawn, "implicitWidth")
    };
    let (marked, plain) = (wide(MARKED), wide("main"));
    assert!(marked > 1.5 * plain, "{marked} wide, \"main\" is {plain}");
}

#[test]
fn the_terminal_prompt_reads_its_project_branch_and_model_as_words() {
    use crate::workspace::{project, shell_frame, thread};

    let mc = Rc::new(FakeMc::default());
    let mut example = Example::install_on("terminal", 1360.0, Some(mc.clone()));
    let engine = example.engine.clone();
    let mut row = thread("t1", "main", None);
    row[3]["modelSelection"] = serde_json::json!({"instanceId": "codex", "model": "gpt-5"});
    mc.frame(
        &engine,
        "shell",
        "",
        shell_frame(vec![project(serde_json::json!({})), row]),
    );
    Bridge::of(&engine).dispatch(
        &engine,
        "thread.open",
        serde_json::json!({"key": "env-1:t1"}),
    );
    example.window.settle().unwrap();
    example.window.set_accessibility_active(true).unwrap();

    // What the prompt reads out and shows for each status of the checkout.
    let prompt = |example: &mut Example, status: Json| {
        example
            .mc
            .as_ref()
            .unwrap()
            .frame(&example.engine, "vcs", "env-1", status);
        example.window.settle().unwrap();
        let mut names = Vec::new();
        accessible_names(&example.window.accessibility_tree(), &mut names);
        let branch: Vec<String> = names
            .iter()
            .filter(|n| n.starts_with("Branch "))
            .cloned()
            .collect();
        let marks: Vec<String> = example
            .texts(example.root)
            .into_iter()
            .filter(|t| t.starts_with('*') || t.starts_with('↑') || t.starts_with('↓'))
            .collect();
        (names, branch, marks)
    };

    let (names, branch, marks) = prompt(&mut example, checkout("main", false, 0, 0, 0));
    assert!(
        names.iter().any(|n| n == "Project Project"),
        "the project reads as one in {names:?}"
    );
    assert!(
        names.iter().any(|n| n == "Model gpt-5"),
        "the model reads as one in {names:?}"
    );
    assert_eq!(branch, ["Branch main"], "a clean branch carries nothing");
    assert!(marks.is_empty(), "nor shows it: {marks:?}");

    let (_, branch, marks) = prompt(&mut example, checkout("main", true, 1, 0, 0));
    assert_eq!(branch, ["Branch main, 1 change"]);
    assert_eq!(marks, ["*1"]);

    let (_, branch, marks) = prompt(&mut example, checkout("feature", true, 3, 2, 4));
    assert_eq!(branch, ["Branch feature, 3 changes, 2 ahead, 4 behind"]);
    assert_eq!(marks, ["*3", "↑2 ↓4"]);

    let (_, branch, marks) = prompt(&mut example, checkout("feature", false, 0, 0, 1));
    assert_eq!(branch, ["Branch feature, 1 behind"]);
    assert_eq!(marks, ["↓1"]);

    // Changes the MC does not list still count, as one.
    let (_, branch, marks) = prompt(&mut example, checkout("feature", true, 0, 0, 0));
    assert_eq!(branch, ["Branch feature, 1 change"]);
    assert_eq!(marks, ["*1"]);

    // The upstream they are counted against, once the MC names it: read with
    // the counts, and cut in its middle rather than pushing them out.
    let long = format!("origin/{}/tax", "rounding".repeat(12));
    for name in ["main", &long] {
        let (_, branch, marks) = prompt(&mut example, named(name));
        assert_eq!(
            branch,
            [format!("Branch feature, 2 ahead, 4 behind, against {name}")]
        );
        assert_eq!(marks, ["↑2 ↓4"]);
        let upstream = example.item("upstreamName");
        assert!(example.shown(upstream), "{name} shows");
        fits(&example, 1360.0);
        assert_eq!(
            example.engine.read_by_name(upstream, "truncated"),
            Value::Bool(name == long),
            "{name}"
        );
    }
    // Level with it, there is nothing to name.
    let mut level = checkout("feature", false, 0, 0, 0);
    level["event"]["remote"]["upstreamRef"] = "main".into();
    let (_, branch, _) = prompt(&mut example, level);
    assert_eq!(branch, ["Branch feature"]);
    assert!(!example.shown(example.item("upstreamName")));

    // None of the marks is read on its own.
    let (names, _, _) = prompt(&mut example, checkout("feature", true, 3, 2, 4));
    for mark in ["*3", "↑2 ↓4"] {
        assert!(
            !names.iter().any(|n| n == mark),
            "{mark:?} is not read out in {names:?}"
        );
    }

    // A name that reads as markup is shown, and read, as it is.
    let mut marked = named(MARKED);
    marked["event"]["local"]["refName"] = MARKED.into();
    let (_, branch, _) = prompt(&mut example, marked);
    assert_eq!(
        branch,
        [format!(
            "Branch {MARKED}, 2 ahead, 4 behind, against {MARKED}"
        )]
    );
    for name in ["branchName", "upstreamName"] {
        assert_drawn_as_it_is(&example.engine, example.item(name));
    }
}

/// The title bar macOS reports over a window whose content reaches under it
/// (Qt.ExpandedClientAreaHint): SafeArea's top. Ljós does not report the
/// traffic lights' width yet (hal-c2/ljos-ui#1352), so the left stays 0.
const MAC_TITLE_BAR: f64 = 28.0;
/// Where the traffic lights end, as DefaultLayout assumes until then.
const MAC_LIGHTS: f64 = 80.0;

impl Example {
    /// The window as macOS lays it out under a full-size title bar.
    fn under_mac_title_bar(&mut self) {
        ljos_quick::set_safe_area_insets(&self.engine, 0.0, MAC_TITLE_BAR, 0.0, 0.0);
        self.window.settle().unwrap();
    }

    /// With `SHELL_EXAMPLE_PICTURES` set to a directory, a picture of the
    /// window there as `<name>.png`, to look at; else nothing. The last
    /// thing done with a window: the picture leaves the engine on a clock of
    /// its own, which the window's `advance` does not move.
    fn picture(&self, name: &str, width: f64) {
        let Some(dir) = std::env::var_os("SHELL_EXAMPLE_PICTURES") else {
            return;
        };
        let png = ljos::render::render_png(
            &self.engine,
            self.root,
            (width as u32, self.height as u32),
            0,
        )
        .expect("a picture");
        std::fs::write(Path::new(&dir).join(format!("{name}.png")), png).unwrap();
    }
}

#[test]
fn the_folders_example_shortens_the_home_directory() {
    let example = Example::install("folders", 1000.0);
    let shortened = |path: &str| {
        let value = call(
            &example.engine,
            example.root,
            "homeShortened",
            &[Value::from(path)],
        );
        example.engine.to_js_string(&value).to_string()
    };
    assert_eq!(shortened("/home/ada/dev/hal-c2"), "~/dev/hal-c2");
    assert_eq!(shortened("/Users/ada/dev"), "~/dev");
    assert_eq!(shortened("/home/ada"), "~");
    assert_eq!(shortened("/Users/ada/"), "~/");
    assert_eq!(shortened("C:\\Users\\ada\\dev"), "~\\dev");
    assert_eq!(shortened("D:/Users/ada"), "~");
    // Not a home directory, or only one's parent.
    assert_eq!(shortened("/homeless/ada"), "/homeless/ada");
    assert_eq!(shortened("/home"), "/home");
    assert_eq!(shortened("/opt/home/ada"), "/opt/home/ada");
    assert_eq!(
        shortened("C:\\Program Files\\ada"),
        "C:\\Program Files\\ada"
    );
    assert_eq!(shortened(""), "");
    let name = |path: &str| {
        let value = call(
            &example.engine,
            example.root,
            "folderName",
            &[Value::from(path)],
        );
        example.engine.to_js_string(&value).to_string()
    };
    assert_eq!(name("~/dev/hal-c2"), "hal-c2");
    assert_eq!(name("~/dev/hal-c2/"), "hal-c2");
    assert_eq!(name("~\\dev"), "dev");
    assert_eq!(name("~"), "~");
    assert_eq!(name("/"), "/");
}

#[test]
fn the_folders_example_is_headed_by_the_folder_it_browses() {
    let mut example = Example::install("folders", 1400.0);
    let heading = example.item("folderExplorerHeading");
    assert_eq!(text(&example.engine, heading, "text"), "Explorer");
    // The explorer browses only a folder that is there.
    let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let folder = home.path().join("hal-c2");
    std::fs::create_dir(&folder).unwrap();
    example
        .engine
        .write_by_name(
            example.root,
            "browsePath",
            Value::from(folder.to_str().unwrap()),
        )
        .unwrap();
    example.window.settle().unwrap();
    assert_eq!(text(&example.engine, heading, "text"), "hal-c2");
    // The root the explorer chose, which may be the folder's real path.
    let browsing = text(&example.engine, example.root, "browsePath");
    assert!(browsing.ends_with("hal-c2"), "it browses {browsing:?}");
    let shown = call(
        &example.engine,
        example.root,
        "homeShortened",
        &[Value::from(browsing.as_str())],
    );
    let shown = example.engine.to_js_string(&shown).to_string();
    let explorer = example.item("folderExplorer");
    assert_eq!(text(&example.engine, explorer, "headingTip"), shown);
    let title = text(&example.engine, example.root, "title");
    assert!(
        title.starts_with(&format!("{shown} — ")),
        "the window is titled {title:?}"
    );
}

#[test]
fn the_built_in_layout_keeps_clear_of_the_traffic_lights_on_macos() {
    // The folders example is DefaultShell with an explorer in its slot.
    use crate::workspace::{project, shell_frame, thread};

    for width in [1280.0, 640.0] {
        let mc = Rc::new(FakeMc::default());
        let mut example = Example::install_on("folders", width, Some(mc.clone()));
        // A thread open, for its header strip.
        let engine = example.engine.clone();
        mc.frame(
            &engine,
            "shell",
            "",
            shell_frame(vec![
                project(serde_json::json!({})),
                thread("t1", "main", None),
            ]),
        );
        Bridge::of(&engine).dispatch(
            &engine,
            "thread.open",
            serde_json::json!({"key": "env-1:t1"}),
        );
        example.window.settle().unwrap();
        example.picture(&format!("folders-{width}"), width);
        let rail = width < 768.0;
        let hide = example.item("sidebarHideToggle");
        if !rail {
            assert!(
                example.at(hide).0 < MAC_LIGHTS,
                "at {width}, off macOS the toggle sits at the edge"
            );
        }
        example.under_mac_title_bar();
        example.picture(&format!("folders-{width}-mac"), width);
        if rail {
            // The rail is narrower than the lights: it starts under them.
            let expand = example.item("railExpand");
            if example.visible(expand) {
                assert!(
                    example.at(expand).1 >= MAC_TITLE_BAR,
                    "at {width}, the rail starts under the title bar"
                );
            }
            // The explorer, alone at the leading edge, starts under it too.
            let heading = example.item("folderExplorerHeading");
            assert!(example.shown(heading), "at {width}");
            assert!(
                example.at(heading).1 >= MAC_TITLE_BAR,
                "at {width}, the explorer starts under the title bar"
            );
        } else {
            assert!(
                example.at(hide).0 >= MAC_LIGHTS,
                "at {width}, the sidebar's toggle clears the lights"
            );
            let wordmark_band = parent(&example.engine, hide).unwrap();
            assert!(
                example.at(wordmark_band).1 < MAC_TITLE_BAR,
                "at {width}, the brand band is the title band"
            );
        }
        fits(&example, width);

        // With the thread list hidden the header strip lies under the lights.
        if !rail {
            example.toggle_sidebar();
            example.advance(1_000);
            let show = example.item("showSidebarToggle");
            assert!(example.visible(show), "at {width}");
            assert!(
                example.at(show).0 >= MAC_LIGHTS,
                "at {width}, the header's toggle clears the lights"
            );
            let label = example.item("threadLabel");
            assert!(
                example.at(label).0 >= example.at(show).0 + example.width(show),
                "at {width}, the title follows the toggle"
            );
            example.picture(&format!("folders-{width}-mac-collapsed"), width);
        }
    }
}

#[test]
fn the_minimal_example_draws_its_title_bar_at_the_top() {
    for width in [1280.0, 640.0] {
        let mut example = Example::install("minimal", width);
        let bar = example.item("minimalTitleBar");
        // Its theme asks for a frameless window: off macOS the shell draws
        // the title bar, at the top.
        assert!(example.shown(bar), "at {width}");
        assert_eq!(example.at(bar), (0.0, 0.0), "at {width}");
        example.under_mac_title_bar();
        example.picture(&format!("minimal-{width}-mac"), width);
        assert!(example.shown(bar), "at {width}");
        assert_eq!(example.at(bar), (0.0, 0.0), "at {width}");
        assert_eq!(
            number(&example.engine, bar, "height"),
            MAC_TITLE_BAR,
            "at {width}"
        );
        assert!(example.shown(example.centre()), "at {width}");
        // Its threads in but the connection gone, and no thread's header: the
        // chip is in the title bar, beside the title rather than over it.
        first_snapshot(&example.engine);
        example.advance(50);
        let shown = notices(&example);
        assert_eq!(shown.len(), 1, "at {width}");
        assert!(
            lineage(&example.engine, shown[0]).any(|at| at == bar),
            "at {width}, the chip is in the title bar"
        );
        fits(&example, width);
    }
}

/// The folders example following a FakeMc with a thread open.
fn with_thread_open(width: f64) -> Example {
    with_thread_open_and(width, &[])
}

/// [`with_thread_open`] with `files` in the config dir too.
fn with_thread_open_and(width: f64, files: &[(&str, &str)]) -> Example {
    use crate::workspace::{project, shell_frame, thread};
    let mc = Rc::new(FakeMc::default());
    let mut example =
        Example::install_with("folders", width, Some(mc.clone()), |shell| shell, files);
    let engine = example.engine.clone();
    mc.frame(
        &engine,
        "shell",
        "",
        shell_frame(vec![
            project(serde_json::json!({})),
            thread("t1", "main", None),
        ]),
    );
    Bridge::of(&engine).dispatch(
        &engine,
        "thread.open",
        serde_json::json!({"key": "env-1:t1"}),
    );
    example.window.settle().unwrap();
    example
}

/// Every item of the app menu bar that runs a command, with whether the
/// registry has it.
fn menu_commands(example: &Example) -> Vec<(String, bool)> {
    fn walk(engine: &Engine, item: ObjectId, into: &mut Vec<(String, bool)>) {
        if let Value::String(command) = engine.read_by_name(item, "command") {
            let known = !matches!(
                engine.read_by_name(item, "entry"),
                Value::Null | Value::Undefined
            );
            into.push((command.to_string(), known));
        }
        for child in engine.children(item) {
            walk(engine, child, into);
        }
    }
    let mut found = Vec::new();
    walk(&example.engine, menu_bar(example), &mut found);
    found
}

#[test]
fn every_menu_item_runs_a_command_the_shell_has() {
    let example = with_thread_open(1280.0);
    let items = menu_commands(&example);
    assert!(items.len() > 40, "the menus hold {} commands", items.len());
    let missing: Vec<_> = items
        .iter()
        .filter(|(_, known)| !known)
        .map(|(command, _)| command.as_str())
        .collect();
    assert!(missing.is_empty(), "no such commands: {missing:?}");
    // Each item's action is enabled as its command is: the system's menu
    // reads it off the action, so a command that can't run is greyed out
    // there too, and the item follows it.
    let mut differ = Vec::new();
    walk_items(&example, &mut |engine, item| {
        if let Value::Object(entry) = engine.read_by_name(item, "entry") {
            let runs = engine.read_by_name(entry, "enabled") == Value::Bool(true);
            let acts = action_enabled(engine, item) == Value::Bool(true);
            let shown = engine.read_by_name(item, "enabled") == Value::Bool(true);
            if runs != acts || runs != shown {
                differ.push(text(engine, item, "command"));
            }
        }
    });
    assert!(
        differ.is_empty(),
        "enabled unlike their commands: {differ:?}"
    );
    // One that can't run any more is greyed out.
    let commands = hal_c2_shell::commands::Commands::of(&example.engine);
    commands.set_enabled(&example.engine, "chat.new", false);
    let mut example = example;
    example.window.settle().unwrap();
    let mut greyed = Vec::new();
    walk_items(&example, &mut |engine, item| {
        if text(engine, item, "command") == "chat.new" {
            greyed.push((
                action_enabled(engine, item),
                engine.read_by_name(item, "enabled"),
            ));
        }
    });
    assert_eq!(greyed, vec![(Value::Bool(false), Value::Bool(false))]);
}

/// The `enabled` of the action behind a menu item, which the system's menu
/// reads.
fn action_enabled(engine: &Engine, item: ObjectId) -> Value {
    match engine.read_by_name(item, "action") {
        Value::Object(action) => engine.read_by_name(action, "enabled"),
        other => panic!("the item has no action: {other:?}"),
    }
}

/// The app menu bar in the example's window.
fn menu_bar(example: &Example) -> ObjectId {
    find_where(&example.engine, example.root, &|obj| {
        text(&example.engine, obj, "objectName") == "appMenuBar"
    })
    .expect("the window has an app menu bar")
}

/// Runs `f` on every item under the app menu bar.
fn walk_items(example: &Example, f: &mut dyn FnMut(&Engine, ObjectId)) {
    fn walk(engine: &Engine, item: ObjectId, f: &mut dyn FnMut(&Engine, ObjectId)) {
        f(engine, item);
        for child in engine.children(item) {
            walk(engine, child, f);
        }
    }
    walk(&example.engine, menu_bar(example), f);
}

#[test]
fn every_toolbar_command_is_in_the_menu_bar() {
    let example = with_thread_open(1280.0);
    let commands: std::collections::HashSet<String> = menu_commands(&example)
        .into_iter()
        .map(|(command, _)| command)
        .collect();
    // The header's buttons and the command each runs.
    for (button, command) in [
        ("sidebarHideToggle", "sidebar.toggle"),
        ("terminalToggle", "terminal.toggle"),
        ("threadDetailsToggle", "threadPanel.toggle"),
        ("panelToggle", "rightPanel.toggle"),
        ("openEditorButton", "editor.openFavorite"),
    ] {
        example.item(button);
        assert!(
            commands.contains(command),
            "{button} runs {command}, which no menu item does"
        );
    }
    for command in [
        "navigation.back",
        "navigation.forward",
        "thread.stop",
        "thread.resume",
        "thread.pin",
        "thread.settle",
        "thread.copyReference",
        "thread.find",
    ] {
        assert!(commands.contains(command), "no menu item runs {command}");
    }
}

#[test]
fn settings_open_in_a_window_of_their_own_and_closing_it_returns_the_keys() {
    use hal_c2_shell::commands::Commands;
    use ljos_controls::{WindowRequest, WindowSystem};

    let mut example = with_thread_open(1280.0);
    let engine = example.engine.clone();
    let system = WindowSystem::of(&engine);
    // As on a Mac.
    engine
        .write_by_name(example.root, "settingsWindow", Value::Bool(true))
        .unwrap();
    example.window.settle().unwrap();
    let settings = find_where(&engine, example.root, &|obj| {
        text(&engine, obj, "objectName") == "settingsWindow"
    })
    .expect("the shell has a settings window");
    let shown = || engine.read_by_name(settings, "visible") == Value::Bool(true);
    let run = |example: &mut Example, command: &str| {
        assert!(
            Commands::of(&engine).run(&engine, command),
            "{command} runs"
        );
        example.window.settle().unwrap();
    };
    assert!(!shown());
    system.take_requests();

    // ⌘, opens it and gives it the keys; the thread stays in the window.
    run(&mut example, "settings.open");
    assert!(shown());
    assert!(
        system
            .take_requests()
            .contains(&(settings, WindowRequest::Activate)),
        "the settings window takes the keys"
    );
    assert_eq!(
        Bridge::of(&engine).published(&engine, "route").unwrap()["kind"],
        "thread",
        "the main window keeps its thread"
    );
    assert_eq!(text(&engine, example.root, "settingsActive"), "false");
    // Titled by its pane.
    Bridge::of(&engine).dispatch(
        &engine,
        "settings.navigate",
        serde_json::json!({"to": "/settings/keybindings"}),
    );
    example.window.settle().unwrap();
    assert_eq!(text(&engine, settings, "title"), "Keybindings");

    // A second ⌘, brings it forward.
    system.take_requests();
    run(&mut example, "settings.open");
    let requests = system.take_requests();
    assert!(requests.contains(&(settings, WindowRequest::Raise)));
    assert!(requests.contains(&(settings, WindowRequest::Activate)));
    assert_eq!(text(&engine, settings, "title"), "Keybindings");

    // Closing it hands the keys back to the thread's window.
    call(&engine, settings, "close", &[]);
    example.window.settle().unwrap();
    assert!(!shown());
    assert!(
        system
            .take_requests()
            .contains(&(example.root, WindowRequest::Activate)),
        "the thread window gets the keys back"
    );
    let closed = Bridge::of(&engine).published(&engine, "settingsRoute");
    assert_eq!(closed.unwrap()["kind"], "none");
}

/// The theme.json of a theme that puts the menus in the window.
const MENUS_IN_THE_WINDOW: (&str, &str) = ("theme.json", r#"{"window":{"menuBar":true}}"#);

#[test]
fn the_menus_show_in_the_window_off_macos_only_when_the_theme_asks() {
    for (files, shown) in [(&[][..], false), (&[MENUS_IN_THE_WINDOW][..], true)] {
        let example = with_thread_open_and(1280.0, files);
        let bar = menu_bar(&example);
        assert_eq!(example.shown(bar), shown, "with {files:?}");
    }
}

/// The window and the menu bar follow the keyboard into the diff and the
/// files: the thread's find opens from the composer and not from there, and
/// a rule on `filesFocus` runs there only.
#[test]
fn the_diff_and_the_files_are_places_of_their_own_for_the_keys() {
    use ljos::keys::Modifiers;

    let mut example = with_thread_open_and(1280.0, &[MENUS_IN_THE_WINDOW]);
    let engine = example.engine.clone();
    let keymap = hal_c2_shell::controllers::keybindings::Keymap::of(&engine);
    keymap.set_mac(&engine, false);
    let ran = Rc::new(std::cell::Cell::new(0));
    let count = ran.clone();
    hal_c2_shell::commands::Commands::of(&engine).add(
        &engine,
        "script.files.run",
        "Files",
        move |_| count.set(count.get() + 1),
    );
    example.mc.clone().unwrap().frame(
        &engine,
        "config",
        "env-1",
        serde_json::json!({"t": "config.keybindings", "rules": [
            {"key": "mod+shift+y", "command": "script.files.run", "when": "filesFocus"},
        ]}),
    );
    example.window.settle().unwrap();
    let bar = menu_bar(&example);
    let composer = find_where(&engine, example.root, &|obj| {
        engine.read_by_name(obj, "composerInput") == Value::Bool(true)
    })
    .expect("the composer's input");
    let finding = || {
        !Bridge::of(&engine)
            .published(&engine, "threadFind")
            .unwrap_or_default()
            .is_null()
    };
    let press = |example: &mut Example, key: i32, modifiers: Modifiers| {
        example
            .window
            .key(&KeyEvent::press(key).with_modifiers(modifiers));
        example
            .window
            .key(&KeyEvent::release(key).with_modifiers(modifiers));
        example.window.settle().unwrap();
    };
    let shifted = Modifiers::CONTROL | Modifiers::SHIFT;

    let open = |example: &mut Example, tab: &str| {
        Bridge::of(&engine).dispatch(&engine, "panel.open", serde_json::json!({"tab": tab}));
        example.window.settle().unwrap();
    };
    open(&mut example, "diff");
    let diff = example.item("diffPanel");
    open(&mut example, "files");
    let files = example.item("filesPanel");
    let search = example.item("filesSearch");
    for (tab, item, place) in [
        ("diff", diff, "files"),
        ("files", files, "files"),
        ("files", search, "filesEditable"),
    ] {
        open(&mut example, tab);
        call(&engine, item, "forceActiveFocus", &[]);
        example.window.settle().unwrap();
        assert_eq!(text(&engine, example.root, "keyFocus"), place, "in {tab}");
        assert_eq!(text(&engine, bar, "keyFocus"), place, "the menu in {tab}");
        press(&mut example, i32::from(b'F'), Modifiers::CONTROL);
        assert!(
            !finding(),
            "Ctrl+F in {place} leaves the thread's find shut"
        );
        let before = ran.get();
        press(&mut example, i32::from(b'Y'), shifted);
        assert_eq!(ran.get(), before + 1, "the user's own key in {place}");
    }

    call(&engine, composer, "forceActiveFocus", &[]);
    example.window.settle().unwrap();
    assert_eq!(text(&engine, bar, "keyFocus"), "composer");
    let before = ran.get();
    press(&mut example, i32::from(b'Y'), shifted);
    assert_eq!(ran.get(), before, "the user's own key is the files' only");
    press(&mut example, i32::from(b'F'), Modifiers::CONTROL);
    assert!(finding(), "Ctrl+F in the composer opens the thread's find");
}

/// The Edit menu in the window takes the keyboard as it opens, as the bar
/// does when it is clicked: its items still act on the field the user was
/// in.
#[test]
fn the_edit_menu_in_the_window_edits_the_field_the_user_was_in() {
    let mut example = with_thread_open_and(1280.0, &[MENUS_IN_THE_WINDOW]);
    let engine = example.engine.clone();
    let bar = menu_bar(&example);
    let input = find_where(&engine, example.root, &|obj| {
        engine.read_by_name(obj, "composerInput") == Value::Bool(true)
    })
    .expect("the composer's input");
    engine
        .write_by_name(input, "text", Value::from("hello"))
        .unwrap();
    engine
        .invoke_by_name(input, "forceActiveFocus", &[])
        .unwrap();
    engine.invoke_by_name(input, "selectAll", &[]).unwrap();
    example.window.settle().unwrap();

    let edit = find_where(&engine, bar, &|obj| {
        text(&engine, obj, "objectName") == "editMenu"
    })
    .expect("the Edit menu");
    let title = find_where(&engine, bar, &|obj| {
        engine.read_by_name(obj, "menu") == Value::Object(edit)
            && text(&engine, obj, "text") == "Edit"
    })
    .expect("the Edit menu's title in the bar");
    example.click(title);
    assert_eq!(engine.read_by_name(edit, "visible"), Value::Bool(true));
    assert_eq!(
        engine.read_by_name(example.root, "editableFocused"),
        Value::Bool(false),
        "the menu has the keyboard"
    );

    let item = |label: &str| {
        find_where(&engine, edit, &|obj| {
            text(&engine, obj, "text") == label
                && !matches!(
                    engine.read_by_name(obj, "action"),
                    Value::Null | Value::Undefined
                )
        })
        .unwrap_or_else(|| panic!("the Edit menu has {label}"))
    };
    let copy = item("Copy");
    assert_eq!(action_enabled(&engine, copy), Value::Bool(true));
    assert_eq!(action_enabled(&engine, item("Cut")), Value::Bool(true));
    example.click(copy);
    assert_eq!(
        ljos_quick::text_input::Clipboard::of(&engine).text(),
        "hello",
        "Copy copied the composer's selection"
    );
    assert_eq!(engine.read_by_name(edit, "visible"), Value::Bool(false));

    // Once the keyboard is somewhere that isn't a field or the menus, the
    // Edit menu has nothing to act on.
    engine.invoke_by_name(bar, "forceActiveFocus", &[]).unwrap();
    engine
        .invoke_by_name(example.centre(), "forceActiveFocus", &[])
        .unwrap();
    example.window.settle().unwrap();
    assert_eq!(engine.read_by_name(bar, "field"), Value::Null);
}

#[test]
fn the_view_menu_offers_to_hide_the_preview_once_it_is_open() {
    let mut example = with_thread_open(1280.0);
    let label = |example: &Example| {
        let mut found = Vec::new();
        walk_items(example, &mut |engine, item| {
            if text(engine, item, "command") == "preview.toggle" {
                found.push(text(engine, item, "text"));
            }
        });
        found
    };
    assert_eq!(label(&example), ["Show Preview"]);
    let commands = hal_c2_shell::commands::Commands::of(&example.engine);
    assert!(commands.run(&example.engine, "preview.toggle"));
    example.window.settle().unwrap();
    assert_eq!(label(&example), ["Hide Preview"]);
}

/// A folder of projects on this machine, as a user keeps one.
fn code_folder(home: &Path) -> PathBuf {
    let code = home.join("Code");
    for folder in [
        "hal-c2/apps/desktop",
        "hal-c2/apps/server-ex",
        "hal-c2/docs",
        "hal-c2/features",
        "hal-c2/packages",
        "garden-notes/2026",
        "garden-notes/drawings",
        "weather-station/firmware",
        "weather-station/web",
    ] {
        std::fs::create_dir_all(code.join(folder)).unwrap();
    }
    for file in ["hal-c2/README.md", "hal-c2/mise.toml"] {
        std::fs::write(code.join(file), "").unwrap();
    }
    code
}

/// `minutes` before [`NOW_MS`].
fn ago(minutes: i64) -> String {
    let at = 12 * 60 - minutes;
    format!("2026-10-25T{:02}:{:02}:00Z", at / 60, at % 60)
}

/// A busy day over three projects under `code`: three agents at work, one
/// that needs an approval and one an answer, one waiting on its background
/// tasks, one that failed, and finished work.
fn busy_day(code: &Path) -> Json {
    use serde_json::json;
    let project = |id: &str| {
        json!(["a", id, "project", {"id": id, "title": id,
            "workspaceRoot": code.join(id).to_str().unwrap(),
            "createdAt": ago(700), "updatedAt": ago(9)}])
    };
    let thread = |id: &str, project: &str, title: &str, minutes: i64, extra: Json| {
        let mut row = json!({"id": id, "projectId": project, "title": title, "branch": "main",
            "worktreePath": null, "createdAt": ago(600), "updatedAt": ago(minutes),
            "latestUserMessageAt": ago(minutes),
            "modelSelection": {"instanceId": "codex", "model": "gpt-5"}});
        row.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        json!(["a", id, "thread", row])
    };
    let working = |started: i64| {
        json!({"status": "running", "latestRunId": "r", "activeRunId": "r",
            "latestRunStartedAt": ago(started)})
    };
    let mut open = working(12);
    open["branch"] = json!("feat/sidebar-rows");
    let rows = vec![
        project("hal-c2"),
        project("garden-notes"),
        project("weather-station"),
        thread(
            "t1",
            "hal-c2",
            "Keep sidebar rows aligned at twice the text size",
            2,
            open,
        ),
        thread(
            "t2",
            "weather-station",
            "Read the rain gauge over serial",
            6,
            working(41),
        ),
        thread(
            "t3",
            "hal-c2",
            "Sort threads by when they need you",
            8,
            working(3),
        ),
        thread(
            "t4",
            "hal-c2",
            "Drop the unused migration table",
            11,
            json!({"status": "running", "latestRunId": "r", "activeRunId": "r",
                "latestRunStartedAt": ago(20),
                "pendingRuntimeRequest": {"kind": "command_approval", "requestId": "q1"}}),
        ),
        thread(
            "t5",
            "garden-notes",
            "Turn the planting plan into a calendar",
            17,
            json!({"status": "running", "latestRunId": "r", "activeRunId": "r",
                "latestRunStartedAt": ago(22),
                "pendingRuntimeRequest": {"kind": "user_input", "requestId": "q2"}}),
        ),
        thread(
            "t6",
            "hal-c2",
            "Run the scroll benchmark overnight",
            25,
            json!({"status": "idle", "latestRunId": "r", "latestRunCompletedAt": ago(25),
                "pendingBackgroundTasks": [{"id": "b1"}]}),
        ),
        thread(
            "t7",
            "weather-station",
            "Flash the new firmware",
            38,
            json!({"status": "failed", "latestRunId": "r", "latestRunCompletedAt": ago(38)}),
        ),
        thread(
            "t8",
            "garden-notes",
            "Label last summer's photos",
            55,
            json!({"status": "completed", "latestRunId": "r", "latestRunCompletedAt": ago(55)}),
        ),
        thread(
            "t9",
            "hal-c2",
            "Shorten the first launch",
            300,
            json!({"settledOverride": "settled", "settledAt": ago(290)}),
        ),
        thread(
            "t10",
            "weather-station",
            "Chart a week of wind",
            400,
            json!({"settledOverride": "settled", "settledAt": ago(380)}),
        ),
    ];
    json!({"t": "shell",
        "mcs": [{"mc": "a", "online": true, "epoch": "e", "rev": 1,
                 "environment": {"environmentId": "env-1", "label": "This computer",
                    "capabilities": {"threadSettlement": true, "threadSnooze": true}}}],
        "rows": rows})
}

/// The open thread's conversation: a question answered, and a turn under way.
fn conversation() -> [Json; 2] {
    use serde_json::json;
    // The timeline counts a turn's time on the computer's own clock.
    let began = (chrono::Utc::now() - chrono::TimeDelta::minutes(12)).to_rfc3339();
    let item = |id: &str, kind: &str, run: &str, ordinal: usize, text: &str, at: i64| {
        json!(["turn-item", id, {"id": id, "type": kind, "runId": run, "ordinal": ordinal,
            "text": text, "status": "completed", "startedAt": ago(at), "updatedAt": ago(at)}])
    };
    [
        json!({"t": "snapshot", "part": 0, "done": true, "offset": 1, "handle": "h", "floor": null,
        "rows": [
            ["run", "r0", {"id": "r0", "ordinal": 1, "status": "completed",
                "startedAt": ago(34), "completedAt": ago(30)}],
            ["run", "r", {"id": "r", "ordinal": 2, "status": "running", "startedAt": began}],
            item("m1", "user_message", "r0", 1,
                "The sidebar's rows drift apart when I double the text size. Can you see why?", 34),
            item("m2", "assistant_message", "r0", 2,
                "Two of the three icons are sized in pixels, so they stay small while the \
                 label beside them grows. The third follows the type scale, which is why only \
                 that row lines up.\n\nI can move all three onto the same scale. It touches \
                 `SidebarThreadRow.qml` and nothing else.", 30),
            item("m3", "user_message", "r", 3,
                "Do that, and check it at one and a half as well.", 12),
            item("m4", "assistant_message", "r", 4,
                "All three icons follow the type scale now. Rendering the list at 1x, 1.5x and \
                 2x to compare the baselines.", 2),
        ]}),
        json!({"t": "live", "offset": 1, "handle": "h"}),
    ]
}

/// `name` on a busy day, in a window of `size`, in the system's dark or light.
fn busy(name: &str, size: (f64, f64), dark: bool) -> Example {
    let mc = Rc::new(FakeMc::default());
    let mut example =
        Example::install_sized(name, size, Some(mc.clone()), |shell| shell, &[], true);
    let engine = example.engine.clone();
    ljos::testing::update_system_prefs(&engine, |p| {
        p.color_scheme = if dark {
            ljos::prelude::ColorScheme::Dark
        } else {
            ljos::prelude::ColorScheme::Light
        }
    });
    let code = code_folder(example._home.path());
    let bridge = Bridge::of(&engine);
    mc.frame(&engine, "shell", "", busy_day(&code));
    bridge.dispatch(
        &engine,
        "thread.open",
        serde_json::json!({"key": "env-1:t1"}),
    );
    connection_live(&engine);
    for frame in conversation() {
        mc.frame(&engine, "stream", "env-1", frame);
    }
    mc.frame(
        &engine,
        "vcs",
        "env-1",
        checkout("feat/sidebar-rows", true, 3, 2, 0),
    );
    // Past the shell's opening animations.
    example.advance(1000);
    example
}

/// The example on a busy day at both sizes and in each appearance it has, to
/// look at (`SHELL_EXAMPLE_PICTURES`). Under reduced motion, so the
/// dashboard's cat is on its still frame in every picture.
fn pictures_of_a_busy_day(name: &str, appearances: &[&str]) {
    for (size, label) in [((1280.0, 800.0), "wide"), ((900.0, 600.0), "small")] {
        for look in appearances {
            let day = || {
                let mut example = busy(name, size, *look == "dark");
                example.reduce_motion(true);
                example.advance(1000);
                example
            };
            day().picture(&format!("busy-{name}-{label}-{look}"), size.0);
            if name == "dashboard" {
                let mut example = day();
                example
                    .engine
                    .write_by_name(example.root, "drawerOpen", Value::Bool(true))
                    .unwrap();
                example.advance(3000);
                example.picture(&format!("busy-{name}-{label}-{look}-drawer"), size.0);
            }
        }
    }
}

#[test]
fn the_dashboard_example_on_a_busy_day() {
    pictures_of_a_busy_day("dashboard", &["light"]);
}

#[test]
fn the_folders_example_on_a_busy_day() {
    pictures_of_a_busy_day("folders", &["light", "dark"]);
}

#[test]
fn the_glass_example_on_a_busy_day() {
    pictures_of_a_busy_day("glass", &["light", "dark"]);
}

#[test]
fn the_minimal_example_on_a_busy_day() {
    pictures_of_a_busy_day("minimal", &["dark"]);
}

#[test]
fn the_terminal_example_on_a_busy_day() {
    pictures_of_a_busy_day("terminal", &["dark"]);
}

/// Every item named `name` that shows, some of it in the window.
fn all_shown(example: &Example, name: &str) -> Vec<ObjectId> {
    let mut found = Vec::new();
    let mut stack = vec![example.root];
    while let Some(item) = stack.pop() {
        stack.extend(example.engine.children(item));
        if text(&example.engine, item, "objectName") == name
            && example.shown(item)
            && on_screen(example, item)
        {
            found.push(item);
        }
    }
    found
}

/// The key of the thread the window shows.
fn open_key(engine: &Engine) -> Json {
    Bridge::of(engine).published(engine, "route").unwrap()["threadKey"].clone()
}

/// A field of what the shell publishes about how many agents work, need the
/// person and failed.
fn tally(engine: &Engine, field: &str) -> Json {
    Bridge::of(engine).published(engine, "sidebar").unwrap()["tally"][field].clone()
}

#[test]
fn every_example_shows_who_works_and_takes_you_to_who_needs_you() {
    for name in ["dashboard", "folders", "glass", "minimal", "terminal"] {
        for width in [1280.0, 900.0] {
            let mut example = busy(name, (width, HEIGHT), true);
            let engine = example.engine.clone();
            example.window.set_accessibility_active(true).unwrap();
            let mut names = Vec::new();
            accessible_names(&example.window.accessibility_tree(), &mut names);
            for (count, says) in [
                ("tallyWorking", "4 agents working"),
                ("tallyNeedsYou", "2 agents need you"),
                ("tallyFailed", "1 agent failed"),
            ] {
                assert_eq!(
                    all_shown(&example, count).len(),
                    1,
                    "{name} at {width} shows {count} once"
                );
                assert!(
                    names.iter().any(|n| n == says),
                    "{name} at {width} reads {says:?} in {names:?}"
                );
            }
            example.window.set_accessibility_active(false).unwrap();

            // One press goes to the thread that has waited longest, the next
            // press to the other one.
            for _ in 0..2 {
                let next = tally(&engine, "needsYouNext");
                assert!(next.is_string(), "a thread to go to: {next}");
                assert_ne!(next, open_key(&engine));
                let needs_you = all_shown(&example, "tallyNeedsYou")[0];
                example.click(needs_you);
                assert_eq!(open_key(&engine), next, "{name} at {width} opens it");
            }
        }
    }
}

#[test]
fn the_dashboard_cat_says_who_needs_you_and_its_rail_which_project() {
    let mut example = busy("dashboard", (1280.0, HEIGHT), false);
    let engine = example.engine.clone();
    // hal-c2 has a thread that needs an approval, garden-notes one that needs
    // an answer, and weather-station one that failed beside one at work.
    let mut badged = Vec::new();
    let mut stack = vec![example.root];
    while let Some(item) = stack.pop() {
        stack.extend(engine.children(item));
        if text(&engine, item, "objectName") == "railBadge" && example.shown(item) {
            badged.push(item);
        }
    }
    assert_eq!(badged.len(), 3, "each project's button has its state");
    example.window.set_accessibility_active(true).unwrap();
    let mut names = Vec::new();
    accessible_names(&example.window.accessibility_tree(), &mut names);
    for says in [
        "hal-c2, Needs approval",
        "garden-notes, Needs answer",
        "weather-station, Working",
    ] {
        assert!(names.iter().any(|n| n == says), "{says:?} in {names:?}");
    }
    example.window.set_accessibility_active(false).unwrap();

    engine
        .write_by_name(example.root, "drawerOpen", Value::Bool(true))
        .unwrap();
    example.advance(3_000);
    let report = example.item("catReport");
    assert_eq!(text(&engine, report, "text"), "2 agents need you");
    let next = tally(&engine, "needsYouNext");
    let go = example.item("catGo");
    example.click(go);
    assert_eq!(open_key(&engine), next);
    example.advance(1_000);
    let drawer = example.item("drawer");
    assert!(!example.shown(drawer), "the drawer makes way for it");
}

#[test]
fn the_folders_example_starts_where_the_projects_lie_side_by_side() {
    let mut example = busy("folders", (1280.0, HEIGHT), true);
    example.advance(1_000);
    let heading = example.item("folderExplorerHeading");
    assert_eq!(text(&example.engine, heading, "text"), "Code");
    let mut states: Vec<String> = all_shown(&example, "folderState")
        .into_iter()
        .map(|item| text(&example.engine, item, "text"))
        .collect();
    states.sort();
    assert_eq!(states, ["Needs answer", "Needs approval", "Working"]);
}

/// The MC says that `threads` of the [`busy_day`] have finished, and need
/// nobody.
fn finished(example: &mut Example, threads: &[&str]) {
    use serde_json::json;
    let day = busy_day(&example._home.path().join("Code"));
    let rows: Vec<Json> = day["rows"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|row| threads.contains(&row[1].as_str().unwrap()))
        .map(|row| {
            let mut fields = row[3].clone();
            let thread = fields.as_object_mut().unwrap();
            thread.remove("pendingRuntimeRequest");
            thread.remove("activeRunId");
            thread.insert("status".into(), json!("completed"));
            thread.insert("latestRunCompletedAt".into(), json!(ago(1)));
            json!([row[1], row[2], fields])
        })
        .collect();
    assert_eq!(rows.len(), threads.len(), "the day has {threads:?}");
    example.mc.as_ref().unwrap().frame(
        &example.engine,
        "shell",
        "",
        json!({"t": "shell.rows", "mc": "a", "epoch": "e", "rev": 2, "rows": rows}),
    );
    example.advance(1_000);
}

// The cat's report, its button's words and where the button goes are about
// the same threads: with only the open thread waiting, there is nowhere to
// go, though another failed.
#[test]
fn the_dashboard_cat_never_reports_one_thread_and_opens_another() {
    let mut example = busy("dashboard", (1280.0, HEIGHT), false);
    let engine = example.engine.clone();
    Bridge::of(&engine).dispatch(
        &engine,
        "thread.open",
        serde_json::json!({"key": "env-1:t4"}),
    );
    finished(&mut example, &["t5"]);
    engine
        .write_by_name(example.root, "drawerOpen", Value::Bool(true))
        .unwrap();
    example.advance(3_000);
    assert_eq!(open_key(&engine), "env-1:t4");
    assert_eq!(tally(&engine, "needsYou"), 1);
    assert_eq!(tally(&engine, "needsYouNext"), Json::Null);
    assert_eq!(tally(&engine, "failedNext"), "env-1:t7");
    let report = example.item("catReport");
    let go = example.item("catGo");
    assert_eq!(text(&engine, report, "text"), "1 agent needs you");
    assert!(!example.shown(go), "the one that needs you is open already");

    finished(&mut example, &["t4"]);
    assert_eq!(text(&engine, report, "text"), "1 agent failed");
    assert!(example.shown(go), "the failed thread is a press away");
    assert_eq!(text(&engine, go, "text"), "See what failed");
    example.click(go);
    assert_eq!(open_key(&engine), "env-1:t7");
}

/// The rail's button the keyboard is on after each of `presses` of `key`.
fn along_rail(example: &mut Example, key: i32, presses: usize) -> Vec<String> {
    (0..presses)
        .map(|_| {
            example.window.key(&KeyEvent::press(key));
            example.window.settle().unwrap();
            match example.engine.read_by_name(example.root, "activeFocusItem") {
                Value::Object(item) => text(&example.engine, item, "text"),
                other => panic!("the keyboard is on no item: {other:?}"),
            }
        })
        .collect()
}

/// The keyboard on the dashboard rail's first button.
fn on_rail(example: &Example) {
    let engine = &example.engine;
    // Only the rail's buttons wear a badge.
    let first = find_where(engine, example.root, &|obj| {
        engine.find_property(obj, "badge").is_some() && text(engine, obj, "text") == "Dashboard"
    })
    .expect("the rail starts with the dashboard's button");
    call(engine, first, "forceActiveFocus", &[]);
}

#[test]
fn the_arrow_keys_go_along_the_dashboard_rail() {
    let mut example = busy("dashboard", (1280.0, HEIGHT), false);
    on_rail(&example);
    let down = along_rail(&mut example, qt::KEY_DOWN, 11);
    let mut projects = down[1..4].to_vec();
    projects.sort();
    assert_eq!(down[0], "All projects");
    assert_eq!(projects, ["garden-notes", "hal-c2", "weather-station"]);
    assert_eq!(
        down[4..],
        [
            "New thread",
            "Pull requests",
            "Usage",
            "Command palette",
            "Add project",
            "Settings",
            // The last one keeps the keyboard.
            "Settings",
        ]
    );
    // Back the way it came, and the first one keeps the keyboard.
    let up = along_rail(&mut example, qt::KEY_UP, 11);
    let mut back: Vec<String> = down[..9].iter().rev().cloned().collect();
    back.extend(["Dashboard".to_owned(), "Dashboard".to_owned()]);
    assert_eq!(up, back);

    // With no project there is no thread to start: its button is passed over.
    let mut empty = Example::install("dashboard", 1280.0);
    on_rail(&empty);
    assert_eq!(
        along_rail(&mut empty, qt::KEY_DOWN, 2),
        ["All projects", "Pull requests"]
    );
}

#[test]
fn the_terminal_prompt_is_red_for_a_failure_then_yellow_for_who_needs_you() {
    let mut example = busy("terminal", (1280.0, HEIGHT), true);
    let engine = example.engine.clone();
    let root = example.root;
    let [red, yellow, green] = ["red", "yellow", "green"].map(|name| text(&engine, root, name));
    assert!(
        red != yellow && yellow != green && red != green,
        "three colours: {red}, {yellow}, {green}"
    );
    let mark = example.item("promptMark");
    // One failed and two need you: the failure comes first.
    assert_eq!(text(&engine, mark, "color"), red);
    finished(&mut example, &["t7"]);
    assert_eq!(text(&engine, mark, "color"), yellow);
    finished(&mut example, &["t4", "t5"]);
    assert_eq!(text(&engine, mark, "color"), green);
}
