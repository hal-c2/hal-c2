//! The example shells (`apps/desktop/examples`) installed as a
//! user installs one, their files copied into the config dir, and made on
//! the checkout's bricks, as desktop-qt's tst_ShellExamples makes them: each
//! compiles, loads in place of the built-in shell, and shows what it is for.

use std::path::{Path, PathBuf};
use std::rc::Rc;

use hal_c2_shell::Launch;
use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::Disconnected;
use hal_c2_shell::qml::Roots;
use hal_c2_shell::runtime::{self, ShellRuntime};
use ljos::App;
use ljos::dev::Severity;
use ljos::item::PointerEvent;
use ljos::prelude::{Engine, ObjectId, Value};
use ljos::testing::TestWindow;
use tempfile::TempDir;

use crate::common::{FakeMc, call, compile_roots, number, text};

/// 2026-10-25T12:00:00Z, the dashboard's today.
const NOW_MS: f64 = 1_792_929_600_000.0;

const HEIGHT: f64 = 880.0;

/// An example's shell in a window `width` wide.
struct Example {
    engine: Engine,
    window: TestWindow,
    root: ObjectId,
    /// The MC the shell follows, when the test plays one.
    mc: Option<Rc<FakeMc>>,
    _home: TempDir,
}

impl Example {
    /// `name`'s files copied into a new config dir, beside the preferences
    /// of a user past onboarding, then the shell compiled and opened.
    fn install(name: &str, width: f64) -> Example {
        Example::install_on(name, width, None)
    }

    /// [`Example::install`] following the cluster through `mc`, which the
    /// test plays, in place of an MC it never reaches.
    fn install_on(name: &str, width: f64, mc: Option<Rc<FakeMc>>) -> Example {
        Example::install_with(name, width, mc, &[])
    }

    /// [`Example::install_on`] with `files` (name, content) written into the
    /// config dir beside the example's, such as a theme.json.
    fn install_with(
        name: &str,
        width: f64,
        mc: Option<Rc<FakeMc>>,
        files: &[(&str, &str)],
    ) -> Example {
        let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let config = home.path().join("config");
        std::fs::create_dir(&config).unwrap();
        for entry in std::fs::read_dir(examples().join(name)).unwrap() {
            let path = entry.unwrap().path();
            std::fs::copy(&path, config.join(path.file_name().unwrap())).unwrap();
        }
        for (file, content) in files {
            std::fs::write(config.join(file), content).unwrap();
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
        for (name, size) in [("width", width), ("height", HEIGHT)] {
            engine.write_by_name(root, name, Value::from(size)).unwrap();
        }
        window.settle().unwrap();
        let example = Example {
            engine,
            window,
            root,
            mc,
            _home: home,
        };
        assert_eq!(
            example.runtime("lastError"),
            "",
            "{name} loads without an error"
        );
        assert_eq!(example.runtime("usingUserShell"), "true", "{name} is shown");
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

#[test]
fn the_examples_sidebars_snap_under_reduce_motion() {
    for name in ["minimal", "terminal"] {
        let mut example = Example::install(name, 1400.0);
        let sidebar = example.sidebar();
        let open = example.width(sidebar);
        assert!(open > 0.0, "{name}'s sidebar shows");

        // Moving: a frame into the slide, the list is part way closed.
        example.toggle_sidebar();
        example.advance(16);
        let sliding = example.width(sidebar);
        assert!(
            sliding > 0.0 && sliding < open,
            "{name}'s sidebar slides: {sliding} of {open}"
        );
        example.advance(1_000);
        example.toggle_sidebar();
        example.advance(1_000);
        assert_eq!(example.width(sidebar), open);

        // Less motion, asked for while the shell runs: the first frame has
        // it closed, and the next open has it whole.
        example.reduce_motion(true);
        example.toggle_sidebar();
        example.advance(16);
        assert_eq!(example.width(sidebar), 0.0, "{name}'s sidebar snaps shut");
        example.toggle_sidebar();
        example.advance(16);
        assert_eq!(example.width(sidebar), open, "{name}'s sidebar snaps open");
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

    // None of the marks is read on its own.
    let (names, _, _) = prompt(&mut example, checkout("feature", true, 3, 2, 4));
    for mark in ["*3", "↑2 ↓4"] {
        assert!(
            !names.iter().any(|n| n == mark),
            "{mark:?} is not read out in {names:?}"
        );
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
    /// window there as `<name>.png`, to look at; else nothing.
    fn picture(&self, name: &str, width: f64) {
        let Some(dir) = std::env::var_os("SHELL_EXAMPLE_PICTURES") else {
            return;
        };
        let png =
            ljos::render::render_png(&self.engine, self.root, (width as u32, HEIGHT as u32), 0)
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
        // Not connected: its notice shows under the title bar, not over the title.
        let notice = example.item("minimalConnectionNotice");
        assert!(example.shown(notice), "at {width}");
        assert!(example.at(notice).1 >= MAC_TITLE_BAR, "at {width}");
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
    let mut example = Example::install_with("folders", width, Some(mc.clone()), files);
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
        "thread.pin",
        "thread.settle",
        "thread.copyReference",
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
