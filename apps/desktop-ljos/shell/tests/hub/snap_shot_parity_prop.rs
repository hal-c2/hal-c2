//! Snap Shot's settings on a fake desktop portal (the retired Qt client's
//! SnapShotProp and SnapShotRegression). The user turns Snap Shot on and off,
//! walks into setup and out of it, records, saves and discards shortcuts,
//! leaves the panel and presses the shortcut. The saved shortcut changes only
//! on a save of a shortcut the desktop can take; the desktop holds it exactly
//! while Snap Shot is on; recording pauses captures and ends when the panel
//! closes; closing setup unfinished leaves Snap Shot as setup found it. The
//! desktop may answer a shortcut check late, and only the newest check counts;
//! it may refuse to pause, and then nothing records; and while it is asked
//! again setup stays where it is.
//!
//! The desktop answers its checks oldest first (`Event::Checked` names no
//! check: the controller counts the answers it is owed and keeps the last), so
//! unlike the Qt model this one never answers a newer check before an older.

use std::cell::RefCell;
use std::rc::Rc;

use hal_c2_shell::controllers::snap_shot::{SnapShot, deliver};
use hal_c2_shell::keybindings::qt;
use hal_c2_shell::snap_shot::{Backend, Check, Event, Mode, Session, Shortcut, portal_trigger};
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::composer::on_threads_with;
use crate::snap_shot::{set, setting};

const SHIFT: i32 = 0x0200_0000;
const CONTROL: i32 = 0x0400_0000;
const ALT: i32 = 0x0800_0000;
const KEY_F8: i32 = 0x0100_0037;
const KEY_F9: i32 = 0x0100_0038;
const KEY_K: i32 = 0x4b;

/// A chord the user presses, and the portal trigger it saves as (none for
/// one the desktop cannot take).
struct Chord {
    key: i32,
    modifiers: i32,
    trigger: &'static str,
}

const CHORDS: [Chord; 3] = [
    Chord {
        key: KEY_F9,
        modifiers: CONTROL | ALT,
        trigger: "CTRL+ALT+F9",
    },
    Chord {
        key: KEY_F8,
        modifiers: CONTROL | SHIFT,
        trigger: "CTRL+SHIFT+F8",
    },
    // Shift alone is for typing.
    Chord {
        key: KEY_K,
        modifiers: SHIFT,
        trigger: "",
    },
];

/// The desktop: grants every trigger at once and counts captures. Shortcut
/// checks wait for an answer while `hold`.
#[derive(Default)]
struct Desk {
    bound: Option<String>,
    captures: u32,
    hold: bool,
    /// Held checks the desktop owes an answer, oldest first.
    owed: usize,
    refuse_pause: bool,
    paused: bool,
    /// The desktop is being asked again (`Session::checking`).
    working: bool,
    /// Why the desktop could not say what it allows (`Session::permissions_error`).
    permissions_error: String,
    /// The controller asked to watch the permissions.
    watching: bool,
    arrivals: Vec<Event>,
}

struct Portal(Rc<RefCell<Desk>>);

impl Backend for Portal {
    fn session(&self) -> Session {
        Session {
            ready: true,
            mode: Mode::Portal,
            backend: "screenshot-portal".into(),
            desktop: "gnome".into(),
            checking: self.0.borrow().working,
            permissions_error: self.0.borrow().permissions_error.clone(),
            ..Session::default()
        }
    }
    fn shortcut(&self) -> Shortcut {
        Shortcut {
            registered: self.0.borrow().bound.is_some(),
            ..Shortcut::default()
        }
    }
    fn bind(&mut self, trigger: &str) -> Vec<Event> {
        self.0.borrow_mut().bound = Some(trigger.to_owned());
        vec![Event::Changed]
    }
    fn release(&mut self) -> Vec<Event> {
        self.0.borrow_mut().bound = None;
        vec![Event::Changed]
    }
    fn capture(&mut self) -> Vec<Event> {
        self.0.borrow_mut().captures += 1;
        Vec::new()
    }
    fn check_shortcut(&mut self, shortcut: &serde_json::Value) -> Option<Check> {
        let mut desk = self.0.borrow_mut();
        if desk.hold {
            desk.owed += 1;
            return None;
        }
        Some(match portal_trigger(shortcut) {
            Err(problem) => Check {
                available: false,
                message: problem,
            },
            Ok(_) => Check {
                available: true,
                message: "Your desktop will confirm this shortcut when you save it.".into(),
            },
        })
    }
    fn pause(&mut self, paused: bool) -> Result<(), String> {
        let mut desk = self.0.borrow_mut();
        if paused && desk.refuse_pause {
            return Err(String::new());
        }
        desk.paused = paused;
        Ok(())
    }
    fn watch_permissions(&mut self, on: bool) {
        self.0.borrow_mut().watching = on;
    }
    fn arrive(&mut self) -> Vec<Event> {
        std::mem::take(&mut self.0.borrow_mut().arrivals)
    }
}

#[derive(Clone, Debug, Default)]
struct Model {
    panel: bool,
    enabled: bool,
    recording: bool,
    /// Setup is open, and whether Snap Shot was on when it opened.
    setup: Option<bool>,
    /// The saved chord; none is the default (both Shift keys), which the
    /// portal cannot hold.
    saved: Option<usize>,
    candidate: Option<usize>,
    captures: u32,
    /// The desktop holds shortcut checks; each held check, true for the one
    /// that counts.
    hold: bool,
    held: Vec<bool>,
    checking: bool,
    /// The answer that counts.
    check: Option<bool>,
    refuse_pause: bool,
    working: bool,
}

impl Model {
    fn changed(&self) -> bool {
        self.candidate.is_some() && self.candidate != self.saved
    }

    /// Recording a new shortcut sets the last one aside until it stops.
    fn can_save(&self) -> bool {
        !self.recording && self.changed() && self.check.unwrap_or(false)
    }

    fn bound(&self) -> String {
        match self.saved {
            Some(saved) if self.enabled => CHORDS[saved].trigger.to_owned(),
            _ => String::new(),
        }
    }

    fn busy(&self) -> bool {
        self.setup.is_some() && self.working
    }

    fn forget_checks(&mut self) {
        self.held.iter_mut().for_each(|h| *h = false);
        self.checking = false;
        self.check = None;
    }

    fn ask_about_candidate(&mut self) {
        self.forget_checks();
        if !self.changed() {
            return;
        }
        let candidate = self.candidate.unwrap();
        // Refused here, before the desktop is asked.
        if CHORDS[candidate].trigger.is_empty() {
            self.check = Some(false);
        } else if self.hold {
            self.held.push(true);
            self.checking = true;
        } else {
            self.check = Some(true);
        }
    }

    fn stop_recording(&mut self) {
        if std::mem::take(&mut self.recording) {
            self.ask_about_candidate();
        }
    }

    fn open_setup(&mut self) {
        if self.busy() {
            return;
        }
        self.stop_recording();
        self.candidate = None;
        self.forget_checks();
        self.setup = Some(self.enabled);
        self.enabled = true;
    }
}

#[derive(Clone, Debug)]
enum Op {
    /// The window opens the Snap Shot panel, or goes elsewhere in Settings.
    Panel(bool),
    Enable(bool),
    OpenSetup,
    CloseSetup(bool),
    RecordStart,
    Press {
        chord: usize,
        repeat: bool,
    },
    /// Escape, or the row's cancel.
    StopRecording(bool),
    Save,
    Discard,
    /// The user presses the Snap Shot shortcut in another app.
    Shoot,
    HoldChecks(bool),
    /// The desktop answers its oldest held check.
    AnswerCheck(bool),
    RefusePause(bool),
    /// The desktop is asked again about capture, or answers.
    Work(bool),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => any::<bool>().prop_map(Op::Panel),
        1 => any::<bool>().prop_map(Op::Enable),
        1 => Just(Op::OpenSetup),
        1 => any::<bool>().prop_map(Op::CloseSetup),
        2 => Just(Op::RecordStart),
        3 => (0usize..CHORDS.len(), prop_oneof![4 => Just(false), 1 => Just(true)])
            .prop_map(|(chord, repeat)| Op::Press { chord, repeat }),
        1 => any::<bool>().prop_map(Op::StopRecording),
        2 => Just(Op::Save),
        1 => Just(Op::Discard),
        2 => Just(Op::Shoot),
        1 => any::<bool>().prop_map(Op::HoldChecks),
        2 => any::<bool>().prop_map(Op::AnswerCheck),
        1 => any::<bool>().prop_map(Op::RefusePause),
        1 => any::<bool>().prop_map(Op::Work),
    ]
}

/// The ops of the late desktop on its own: long runs of recording and
/// answering, which the wider property rarely reaches.
fn late_op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => Just(Op::RecordStart),
        2 => (0usize..CHORDS.len(), prop_oneof![4 => Just(false), 1 => Just(true)])
            .prop_map(|(chord, repeat)| Op::Press { chord, repeat }),
        2 => any::<bool>().prop_map(Op::AnswerCheck),
        1 => any::<bool>().prop_map(Op::StopRecording),
        1 => Just(Op::Save),
        1 => Just(Op::Discard),
        1 => any::<bool>().prop_map(Op::RefusePause),
        1 => any::<bool>().prop_map(Op::Work),
        1 => Just(Op::OpenSetup),
        1 => any::<bool>().prop_map(Op::CloseSetup),
    ]
}

struct World {
    hub: Hub,
    desk: Rc<RefCell<Desk>>,
    /// A home of its own for each world, removed after the hub drops: the
    /// cases, tests and test processes run side by side.
    _home: tempfile::TempDir,
}

impl World {
    fn new() -> World {
        let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let hub = on_threads_with(
            hal_c2_shell::Launch {
                config_dir: Some(home.path().join("config")),
                data_dir: Some(home.path().join("data")),
                ..hal_c2_shell::Launch::default()
            },
            &["t1"],
        );
        hub.engine.set_wall_clock_origin(Some(1_790_000_000_000.0));
        let desk = Rc::new(RefCell::new(Desk::default()));
        let backend = Portal(desk.clone());
        hub.with_controller::<SnapShot, _>(|c, e| c.set_backend(e, Box::new(backend)));
        set(&hub, "snapShotPlaySound", json!(false));
        World {
            hub,
            desk,
            _home: home,
        }
    }

    fn panel(&self, open: bool) {
        let to = if open {
            "/settings/snap-shot"
        } else {
            "/settings/general"
        };
        self.hub.dispatch("settings.navigate", json!({ "to": to }));
    }

    fn arrive(&self, events: Vec<Event>) {
        self.desk.borrow_mut().arrivals.extend(events);
        deliver(&self.hub.engine);
    }

    fn page(&self) -> serde_json::Value {
        self.hub.published("snapShot")
    }

    /// Applies `op` to a copy of the model, runs it, and checks the app
    /// against the copy.
    fn step(&self, model: &mut Model, op: &Op) {
        let hub = &self.hub;
        match op {
            Op::Panel(open) => {
                model.panel = *open;
                // Leaving the panel ends recording.
                if !open {
                    model.stop_recording();
                }
                self.panel(*open);
            }
            Op::Enable(on) => {
                if *on {
                    model.open_setup();
                } else if !model.busy() {
                    model.stop_recording();
                    model.setup = None;
                    model.enabled = false;
                }
                hub.dispatch("snapShot.enable", json!({"on": on}));
            }
            Op::OpenSetup => {
                model.open_setup();
                hub.dispatch("snapShot.setup.open", json!({}));
            }
            Op::CloseSetup(completed) => {
                if let Some(was_enabled) = model.setup
                    && !model.busy()
                {
                    if !was_enabled && !completed {
                        model.enabled = false;
                    }
                    model.setup = None;
                    model.stop_recording();
                }
                hub.dispatch("snapShot.setup.close", json!({"completed": completed}));
            }
            Op::RecordStart => {
                // Recording starts from the panel's shortcut row.
                if !model.panel {
                    return;
                }
                if !model.busy() {
                    model.forget_checks();
                    if model.recording || !model.refuse_pause {
                        model.recording = true;
                    } else {
                        model.check = Some(false);
                    }
                }
                hub.dispatch("snapShot.record.start", json!({}));
            }
            Op::Press { chord, repeat } => {
                if model.recording && !repeat {
                    model.candidate = Some(*chord);
                    model.stop_recording();
                }
                hub.dispatch(
                    "snapShot.record.key",
                    json!({"key": CHORDS[*chord].key, "modifiers": CHORDS[*chord].modifiers,
                        "repeat": repeat}),
                );
            }
            Op::StopRecording(escape) => {
                model.stop_recording();
                if *escape {
                    hub.dispatch(
                        "snapShot.record.key",
                        json!({"key": qt::KEY_ESCAPE, "modifiers": 0}),
                    );
                } else {
                    hub.dispatch("snapShot.record.cancel", json!({}));
                }
            }
            Op::Save => {
                if model.can_save() {
                    model.saved = model.candidate;
                    model.candidate = None;
                    model.forget_checks();
                }
                hub.dispatch("snapShot.shortcut.save", json!({}));
            }
            Op::Discard => {
                model.stop_recording();
                model.candidate = None;
                model.forget_checks();
                hub.dispatch("snapShot.shortcut.discard", json!({}));
            }
            Op::Shoot => {
                if !model.bound().is_empty() && !model.recording {
                    model.captures += 1;
                }
                // The desktop only sends a shortcut it holds.
                if self.desk.borrow().bound.is_some() {
                    self.arrive(vec![Event::Activated]);
                }
            }
            Op::HoldChecks(on) => {
                model.hold = *on;
                self.desk.borrow_mut().hold = *on;
            }
            Op::AnswerCheck(available) => {
                if model.held.is_empty() {
                    return;
                }
                if model.held.remove(0) {
                    model.checking = false;
                    model.check = Some(*available);
                }
                self.desk.borrow_mut().owed -= 1;
                self.arrive(vec![Event::Checked(Check {
                    available: *available,
                    message: String::new(),
                })]);
            }
            Op::RefusePause(on) => {
                model.refuse_pause = *on;
                self.desk.borrow_mut().refuse_pause = *on;
            }
            Op::Work(on) => {
                model.working = *on;
                self.desk.borrow_mut().working = *on;
                self.arrive(vec![Event::Changed]);
            }
        }
    }

    fn check(&self, model: &Model) -> Result<(), TestCaseError> {
        let page = self.page();
        let shortcut = &page["shortcut"];
        let desk = self.desk.borrow();
        prop_assert_eq!(page["enabled"].as_bool().unwrap_or(false), model.enabled);
        prop_assert_eq!(
            setting(&self.hub, "snapShotEnabled")
                .as_bool()
                .unwrap_or(false),
            model.enabled
        );
        let saved = match model.saved {
            Some(saved) => CHORDS[saved].trigger.to_owned(),
            None => String::new(),
        };
        prop_assert_eq!(
            portal_trigger(&setting(&self.hub, "snapShotShortcut")).unwrap_or_default(),
            saved
        );
        prop_assert_eq!(desk.bound.clone().unwrap_or_default(), model.bound());
        prop_assert_eq!(shortcut["recording"].as_bool(), Some(model.recording));
        prop_assert_eq!(shortcut["changed"].as_bool(), Some(model.changed()));
        prop_assert_eq!(shortcut["canSave"].as_bool(), Some(model.can_save()));
        prop_assert_eq!(!page["wizard"].is_null(), model.setup.is_some());
        prop_assert_eq!(desk.captures, model.captures);
        prop_assert_eq!(desk.paused, model.recording);
        prop_assert_eq!(
            shortcut["status"] == "Checking shortcut…",
            model.checking,
            "status {}",
            shortcut["status"]
        );
        prop_assert_eq!(
            page["wizard"]["busy"].as_bool().unwrap_or(false),
            model.busy()
        );
        // The desktop owes exactly the checks the model holds.
        prop_assert_eq!(desk.owed, model.held.len());
        Ok(())
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 96, ..ProptestConfig::default() })]

    /// The shortcut saves only when asked, is held while Snap Shot is on,
    /// and recording pauses it.
    #[test]
    fn the_shortcut_saves_only_when_asked_is_held_while_snap_shot_is_on_and_recording_pauses_it(
        ops in proptest::collection::vec(op(), 1..40),
    ) {
        let world = World::new();
        let mut model = Model::default();
        world.check(&model)?;
        for op in &ops {
            world.step(&mut model, op);
            world.check(&model).map_err(|e| TestCaseError::fail(format!("after {op:?}: {e}")))?;
        }
    }

    /// Only the newest shortcut check counts, and setup waits while the
    /// desktop is asked.
    #[test]
    fn only_the_newest_shortcut_check_counts_and_setup_waits_while_the_desktop_is_asked(
        ops in proptest::collection::vec(late_op(), 1..40),
    ) {
        let world = World::new();
        world.panel(true);
        world.desk.borrow_mut().hold = true;
        let mut model = Model { panel: true, hold: true, ..Model::default() };
        world.check(&model)?;
        for op in &ops {
            world.step(&mut model, op);
            world.check(&model).map_err(|e| TestCaseError::fail(format!("after {op:?}: {e}")))?;
        }
    }
}

/// A recorded shortcut can still be saved after recording again is
/// cancelled, by Escape or by the row's cancel.
#[test]
fn a_recorded_shortcut_can_be_saved_after_recording_again_is_cancelled() {
    for escape in [true, false] {
        let world = World::new();
        world.panel(true);
        let hub = &world.hub;
        hub.dispatch("snapShot.record.start", json!({}));
        hub.dispatch(
            "snapShot.record.key",
            json!({"key": KEY_F9, "modifiers": CONTROL | ALT}),
        );
        assert_eq!(world.page()["shortcut"]["canSave"], true);
        hub.dispatch("snapShot.record.start", json!({}));
        assert_eq!(world.page()["shortcut"]["recording"], true);
        if escape {
            hub.dispatch(
                "snapShot.record.key",
                json!({"key": qt::KEY_ESCAPE, "modifiers": 0}),
            );
        } else {
            hub.dispatch("snapShot.record.cancel", json!({}));
        }
        let shortcut = &world.page()["shortcut"];
        assert_eq!(shortcut["recording"], false, "escape: {escape}");
        assert_eq!(shortcut["changed"], true, "escape: {escape}");
        assert_eq!(shortcut["canSave"], true, "escape: {escape}");
        hub.dispatch("snapShot.shortcut.save", json!({}));
        assert_eq!(setting(hub, "snapShotShortcut")["key"], "f9");
    }
}

/// A failed permission check says it tries again: the permissions are
/// watched while it stands, with the panel closed and nothing refused, and
/// no longer once a check works.
#[test]
fn a_failed_permission_check_is_tried_again_until_one_works() {
    let world = World::new();
    world.panel(false);
    let hub = &world.hub;
    hub.dispatch("snapShot.enable", json!({"on": true}));
    hub.dispatch("snapShot.setup.close", json!({"completed": true}));
    assert_eq!(world.page()["enabled"], true);
    world.arrive(vec![Event::Changed]);
    assert!(!world.desk.borrow().watching, "nothing to watch for");
    world.desk.borrow_mut().permissions_error = "Could not check permissions.".into();
    world.arrive(vec![Event::Changed]);
    assert!(
        world.desk.borrow().watching,
        "a failed check is tried again"
    );
    world.desk.borrow_mut().permissions_error.clear();
    world.arrive(vec![Event::Changed]);
    assert!(
        !world.desk.borrow().watching,
        "a check that works stops the watch"
    );
}
