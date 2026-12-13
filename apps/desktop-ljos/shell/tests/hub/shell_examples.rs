//! The example shells (`apps/desktop-ljos/examples`) installed as a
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
use ljos::keys::KeyEvent;
use ljos::prelude::{Engine, ObjectId, Value};
use ljos::testing::TestWindow;
use tempfile::TempDir;

use crate::common::{compile_roots, number, text};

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
    _home: TempDir,
}

impl Example {
    /// `name`'s files copied into a new config dir, beside the preferences
    /// of a user past onboarding, then the shell compiled and opened.
    /// [`DEFAULT`] copies none: the built-in shell, DefaultShell.
    fn install(name: &str, width: f64) -> Example {
        Example::install_edited(name, width, |shell| shell)
    }

    /// [`Example::install`], with `edit` made to its shell.qml first, as a
    /// user's copy may differ.
    fn install_edited(name: &str, width: f64, edit: impl Fn(String) -> String) -> Example {
        let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let config = home.path().join("config");
        std::fs::create_dir(&config).unwrap();
        if name != DEFAULT {
            for entry in std::fs::read_dir(examples().join(name)).unwrap() {
                let path = entry.unwrap().path();
                std::fs::copy(&path, config.join(path.file_name().unwrap())).unwrap();
            }
            let shell = config.join("shell.qml");
            let edited = edit(std::fs::read_to_string(&shell).unwrap());
            std::fs::write(&shell, edited).unwrap();
        }
        std::fs::write(
            config.join("preferences.json"),
            r#"{"onboardingCompletedAt":"2026-01-01T00:00:00.000Z"}"#,
        )
        .unwrap();
        let roots = Roots::checkout().with_user(config.clone());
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
        engine.set_wall_clock_origin(Some(NOW_MS));
        // Before the shell starts, for its timers to start on the window's clock.
        let mut window = TestWindow::new(&engine, width, HEIGHT);
        let mc = Rc::new(Disconnected::default());
        hal_c2_shell::start(
            &engine,
            &Launch {
                config_dir: Some(config),
                ..Launch::default()
            },
            mc.clone(),
        );
        engine.set_component_source(compiled.source);
        hal_c2_shell::theme::set_application_font(&engine);
        runtime::open(&engine).unwrap();
        // The shell's `Window`, which the loader at the root shows as the
        // window.
        let root = runtime::window(&engine).unwrap();
        mc.deliver(&engine);
        window.show(root).unwrap();
        window.settle().unwrap();
        // Then resized to the test's size, as tst_ShellExamples resizes it.
        for (name, size) in [("width", width), ("height", HEIGHT)] {
            engine.write_by_name(root, name, Value::from(size)).unwrap();
        }
        window.settle().unwrap();
        let example = Example {
            engine,
            window,
            root,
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

    fn advance(&mut self, ms: u64) {
        self.window.advance(ms).unwrap();
    }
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
        // An OpacityAnimator writes its property once it is done, as Qt's.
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

/// A press target the user can reach: shown, and neither it nor an item it
/// is in disabled (as the content is under a sheet).
fn reachable(example: &Example, item: ObjectId) -> bool {
    presses(&example.engine, item)
        && example.shown(item)
        && lineage(&example.engine, item)
            .all(|at| example.engine.read_by_name(at, "enabled") != Value::Bool(false))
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

/// The window's connection live, as ConnectionHealthController publishes it.
fn connected(engine: &Engine) {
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
    example.advance(50);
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

/// The thread's panel open on the first of `kinds`, a tab of each, as
/// PanelController publishes it.
fn open_inspector(engine: &Engine, kinds: &[&str]) {
    let tabs: Vec<Json> = kinds
        .iter()
        .map(|kind| serde_json::json!({"id": kind, "kind": kind, "title": kind, "dock": "panel"}))
        .collect();
    Bridge::of(engine).publish(
        engine,
        "panel",
        serde_json::json!({
            "threadKey": "local:t1",
            "isOpen": true,
            "transitionMs": 0,
            "activeId": kinds[0],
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
        let panel = find_where(&engine, example.item("glassInspector"), &|obj| {
            engine.find_property(obj, "trailingInset").is_some()
        })
        .expect("the inspector has its RightPanel");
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

/// The glass example's inspector as a sheet (900 wide) with enough tabs to
/// scroll, while the thread's computer, with a long label, is offline: the
/// chip at the tab row's end, its widest, leaves the row its controls and
/// room to show the active tab whole, and covers none of them.
#[test]
fn the_glass_sheet_chip_leaves_the_tab_row_its_room() {
    let width = 900.0;
    let mut example = Example::install("glass", width);
    let engine = example.engine.clone();
    Bridge::of(&engine).publish(&engine, "workspace", open_thread());
    open_inspector(&engine, &["diff", "files", "browser", "terminal", "notes"]);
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

    let shown = notices(&example);
    assert_eq!(shown.len(), 1, "one chip shows");
    let notice = shown[0];
    assert!(
        lineage(&engine, notice).any(|at| text(&engine, at, "objectName") == "glassSheetNotice"),
        "the chip is at the end of the sheet's tab row"
    );
    let sheet = example.item("glassInspector");
    let (sx, _) = example.at(sheet);
    let sheet_end = sx + example.width(sheet);
    let (cx, _) = example.at(notice);
    let tabs = find_where(&engine, sheet, &|obj| {
        engine.find_property(obj, "overflowing").is_some()
    })
    .expect("the sheet has its tab row");
    let (tx, _) = example.at(tabs);
    let viewport = example.width(tabs);
    let active = example.item("panelTab-diff");
    assert!(
        viewport >= example.width(active),
        "the tab row shows the active tab ({}) whole in {viewport}, in a sheet {} wide \
         beside a chip {} wide",
        example.width(active),
        example.width(sheet),
        example.width(notice)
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
