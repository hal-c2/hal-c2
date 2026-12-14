//! Snap Shot on macOS (`MacSnapShot`, its helper panel) on a fake Mac, the
//! port of mobile-qt's tests/prop/tst_MacSnapShotProp.cpp. The user grants
//! and revokes permissions behind the app's back, checks of them fail,
//! shortcuts are bound, tried, refused and lost, captures finish, and the
//! permission panel opens and closes. A shortcut is held exactly when it is
//! asked for, what the app last read allows it and the system lets it (a loss
//! of a shortcut already let go of takes nothing away); it is
//! never taken twice without letting go (nor let go of when not held); each
//! capture ends once; the panel is open only while its permission was missing.
//!
//! Unlike Qt's MacSnapShot, the Rust one keeps one capture waiting at a time
//! (a macOS answer carries no id): a test capture asked while a capture is
//! out is ignored, so the model has one slot, where the Qt one queued them.

use std::cell::RefCell;
use std::rc::Rc;

use hal_c2_shell::snap_shot::mac::{
    self, ACCESSIBILITY, Capture, Inbox, MacPlatform, MacSnapShot, Rect, SCREEN_RECORDING,
    SettingsWindow, Signal,
};
use hal_c2_shell::snap_shot::{Backend, Event, Permissions};
use image::RgbaImage;
use proptest::prelude::*;
use serde_json::{Value, json};

fn shortcut_at(index: usize) -> Value {
    [
        json!({"kind": "both-shift-keys"}),
        json!({"kind": "modifier-pair", "modifier": "alt"}),
        json!({"key": "k", "metaKey": true}),
    ][index]
        .clone()
}

fn trigger_at(index: usize) -> String {
    shortcut_at(index).to_string()
}

#[derive(Default)]
struct Machine {
    allowed: Permissions,
    unreadable: bool,
    refuses: bool,
    held: bool,
    /// Took a shortcut while holding one, or let go of nothing.
    wrong: bool,
    panel: bool,
    /// A capture was asked and not yet answered.
    asked_captures: usize,
    /// macOS lost the held shortcut and the app has not heard yet: it lets
    /// go of it when the app does, unless the app lets go first.
    lost_queued: bool,
}

impl Machine {
    fn take(&mut self) -> bool {
        if self.held {
            self.wrong = true;
        }
        if self.refuses {
            return false;
        }
        self.held = true;
        true
    }
}

struct FakeMac(Rc<RefCell<Machine>>);

impl MacPlatform for FakeMac {
    fn permissions(&mut self) -> Option<Permissions> {
        let machine = self.0.borrow();
        (!machine.unreadable).then_some(machine.allowed)
    }
    fn request(&mut self, _permission: &str) {}
    fn open_settings(&mut self, _permission: &str) {}
    fn watch_pair(&mut self, _modifier: &str) -> bool {
        self.0.borrow_mut().take()
    }
    fn hold_chord(&mut self, _shortcut: &Value) -> bool {
        self.0.borrow_mut().take()
    }
    fn let_go(&mut self) {
        let mut machine = self.0.borrow_mut();
        if !machine.held {
            machine.wrong = true;
        }
        machine.held = false;
        machine.lost_queued = false;
    }
    fn capture(&mut self, _include_text: bool) -> Option<Capture> {
        self.0.borrow_mut().asked_captures += 1;
        None
    }
    fn settings_window(&mut self) -> Option<SettingsWindow> {
        Some(SettingsWindow {
            open: true,
            frontmost: true,
            bounds: Rect::new(0, 0, 1000, 700),
        })
    }
    fn show_helper(&mut self, _bounds: Rect, _text: &str) {
        self.0.borrow_mut().panel = true;
    }
    fn hide_helper(&mut self) {
        self.0.borrow_mut().panel = false;
    }
    fn close_helper(&mut self) {
        self.0.borrow_mut().panel = false;
    }
    fn helper_focused(&mut self) -> bool {
        false
    }
    fn reveal_app(&mut self) {}
    fn focus_app(&mut self) {}
    fn play(&mut self, _sound: &str) {}
}

#[derive(Clone, Debug)]
enum Op {
    SetPermissions {
        screen: bool,
        accessibility: bool,
    },
    SetReadable(bool),
    SetRefuses(bool),
    Refresh,
    Watch(bool),
    IncludeText(bool),
    Bind(usize),
    Release,
    Configure,
    Try(usize),
    Lost,
    /// macOS loses the shortcut, and the app hears of it at its next look
    /// at the inbox, after whatever comes first.
    LostLater,
    Press,
    Shoot,
    TestCapture,
    Finish(bool),
    Allow(bool),
    PanelCheck,
    PanelDismissed,
}

fn op() -> impl Strategy<Value = Op> {
    let flags = || (any::<bool>(), any::<bool>());
    prop_oneof![
        flags().prop_map(|(screen, accessibility)| Op::SetPermissions {
            screen,
            accessibility
        }),
        flags().prop_map(|(screen, accessibility)| Op::SetPermissions {
            screen,
            accessibility
        }),
        any::<bool>().prop_map(Op::SetReadable),
        any::<bool>().prop_map(Op::SetRefuses),
        Just(Op::Refresh),
        Just(Op::Refresh),
        any::<bool>().prop_map(Op::Watch),
        any::<bool>().prop_map(Op::IncludeText),
        (0usize..3).prop_map(Op::Bind),
        (0usize..3).prop_map(Op::Bind),
        Just(Op::Release),
        Just(Op::Configure),
        (0usize..3).prop_map(Op::Try),
        Just(Op::Lost),
        Just(Op::LostLater),
        Just(Op::Press),
        Just(Op::Shoot),
        Just(Op::TestCapture),
        any::<bool>().prop_map(Op::Finish),
        any::<bool>().prop_map(Op::Allow),
        Just(Op::PanelCheck),
        Just(Op::PanelDismissed),
    ]
}

#[derive(Default)]
struct Model {
    allowed: Permissions,
    unreadable: bool,
    refuses: bool,
    probed: bool,
    seen: Option<Permissions>,
    read_failed: bool,
    include_text: bool,
    asked: Option<usize>,
    held: bool,
    /// A loss of the held shortcut waits in the inbox.
    lost_queued: bool,
    watching: bool,
    /// The capture out, if any: true for a test capture.
    pending: Option<bool>,
    captured: usize,
    failed: usize,
    tested: usize,
    presses: usize,
    panel: Option<&'static str>,
}

impl Model {
    fn missing(&self) -> bool {
        let (Some(_), Some(seen)) = (self.asked, self.seen) else {
            return false;
        };
        !seen.screen_recording || (self.include_text && !seen.accessibility)
    }

    fn read(&mut self) {
        self.read_failed = self.unreadable;
        if !self.unreadable {
            self.seen = Some(self.allowed);
        }
    }

    /// The held shortcut is let go: a loss still queued for it is moot.
    fn let_go(&mut self) {
        if self.held {
            self.lost_queued = false;
        }
        self.held = false;
    }

    /// What an unforced pass over the shortcut leaves.
    fn settle(&mut self) {
        if self.asked.is_none() || self.missing() {
            self.let_go();
        } else if !self.held {
            self.held = !self.refuses;
        }
    }

    /// The shortcut is taken again even if held.
    fn retake(&mut self) {
        self.let_go();
        self.held = self.asked.is_some() && !self.missing() && !self.refuses;
    }

    /// The app looks at its inbox: a queued loss takes the shortcut away.
    fn arrive(&mut self) {
        if std::mem::take(&mut self.lost_queued) {
            self.held = false;
        }
    }

    fn refresh(&mut self) {
        self.probed = true;
        self.read();
        self.settle();
    }

    fn has(&self, permission: &str) -> bool {
        if self.unreadable {
            return false;
        }
        if permission == SCREEN_RECORDING {
            self.allowed.screen_recording
        } else {
            self.allowed.accessibility
        }
    }
}

struct Sut {
    machine: Rc<RefCell<Machine>>,
    backend: MacSnapShot,
    inbox: Inbox,
    captured: usize,
    failed: usize,
    tested: usize,
    presses: usize,
}

impl Sut {
    fn new() -> Sut {
        let machine = Rc::new(RefCell::new(Machine::default()));
        // The one way to an Inbox is the factory `create` hands one to.
        let held = Rc::new(RefCell::new(None));
        let sink = held.clone();
        mac::set_factory(Some(Rc::new(move |inbox: Inbox| {
            *sink.borrow_mut() = Some(inbox);
            None
        })));
        let _ = mac::create();
        mac::set_factory(None);
        let inbox = held.borrow_mut().take().expect("create asked for a system");
        let mut backend =
            MacSnapShot::new(Box::new(FakeMac(machine.clone())), inbox.clone(), false);
        backend.set_include_accessibility(true);
        Sut {
            machine,
            backend,
            inbox,
            captured: 0,
            failed: 0,
            tested: 0,
            presses: 0,
        }
    }

    fn count(&mut self, events: Vec<Event>) {
        for event in events {
            match event {
                Event::Captured(_) => self.captured += 1,
                // The shortcut being lost says so through the same event.
                Event::Failed(message) => {
                    if !message.contains("not available") && !message.contains("already used") {
                        self.failed += 1;
                    }
                }
                Event::Tested(_) => self.tested += 1,
                Event::Activated => self.presses += 1,
                _ => {}
            }
        }
    }

    fn arrive(&mut self) {
        {
            // The loss macOS queued lands with the app's look at it.
            let mut machine = self.machine.borrow_mut();
            if std::mem::take(&mut machine.lost_queued) {
                machine.held = false;
            }
        }
        let events = self.backend.arrive();
        self.count(events);
    }
}

fn check(model: &Model, sut: &Sut) -> Result<(), TestCaseError> {
    let machine = sut.machine.borrow();
    prop_assert!(
        !machine.wrong,
        "a shortcut taken twice, or let go of when not held"
    );
    prop_assert_eq!(machine.held, model.held);
    let session = sut.backend.session();
    let shortcut = sut.backend.shortcut();
    prop_assert_eq!(session.ready, model.probed);
    prop_assert_eq!(session.permissions_error.is_empty(), !model.read_failed);
    prop_assert_eq!(session.message.is_empty(), !model.missing());
    if model.probed {
        prop_assert_eq!(session.permissions, Some(model.seen.unwrap_or_default()));
    }
    prop_assert_eq!(shortcut.registered, model.held);
    // A shortcut wanted, allowed and not held says why.
    if model.asked.is_some() && !model.missing() && !model.held {
        prop_assert!(!shortcut.message.is_empty());
    }
    prop_assert_eq!(machine.asked_captures, model.pending.map_or(0, |_| 1));
    prop_assert_eq!(sut.captured, model.captured);
    prop_assert_eq!(sut.failed, model.failed);
    prop_assert_eq!(sut.tested, model.tested);
    prop_assert_eq!(sut.presses, model.presses);
    prop_assert_eq!(sut.backend.helper().open(), model.panel.is_some());
    prop_assert_eq!(sut.backend.helper().permission(), model.panel.unwrap_or(""));
    prop_assert_eq!(machine.panel, model.panel.is_some());
    Ok(())
}

fn run(ops: Vec<Op>) -> Result<(), TestCaseError> {
    let mut sut = Sut::new();
    let mut model = Model {
        include_text: true,
        ..Model::default()
    };
    for op in ops {
        match op {
            Op::SetPermissions {
                screen,
                accessibility,
            } => {
                let allowed = Permissions {
                    screen_recording: screen,
                    accessibility,
                };
                model.allowed = allowed;
                sut.machine.borrow_mut().allowed = allowed;
            }
            Op::SetReadable(on) => {
                model.unreadable = !on;
                sut.machine.borrow_mut().unreadable = !on;
            }
            Op::SetRefuses(on) => {
                model.refuses = on;
                sut.machine.borrow_mut().refuses = on;
            }
            Op::Refresh => {
                model.refresh();
                let events = sut.backend.refresh();
                sut.count(events);
            }
            Op::Watch(on) => {
                // Starting to watch looks at once.
                if on && !model.watching {
                    model.refresh();
                }
                model.watching = on;
                model.arrive();
                sut.backend.watch_permissions(on);
                sut.arrive();
            }
            Op::IncludeText(on) => {
                if on != model.include_text {
                    model.include_text = on;
                    if model.probed {
                        model.settle();
                    }
                }
                model.arrive();
                sut.backend.set_include_accessibility(on);
                sut.arrive();
            }
            Op::Bind(index) => {
                if model.asked != Some(index) {
                    model.asked = Some(index);
                    model.retake();
                }
                let events = sut.backend.bind(&trigger_at(index));
                sut.count(events);
            }
            Op::Release => {
                model.asked = None;
                model.settle();
                let events = sut.backend.release();
                sut.count(events);
            }
            Op::Configure => {
                model.retake();
                let events = sut.backend.configure();
                sut.count(events);
            }
            Op::Try(index) => {
                // Setup tries a shortcut: whatever is held comes back
                // afterwards if it can.
                if model.held {
                    model.let_go();
                    model.held = !model.refuses;
                }
                let answer = sut
                    .backend
                    .check_shortcut(&shortcut_at(index))
                    .expect("a check");
                prop_assert_eq!(answer.available, !model.refuses);
                if answer.available {
                    prop_assert!(!answer.message.contains("not available"));
                } else {
                    prop_assert!(!answer.message.is_empty());
                }
            }
            Op::Lost => {
                // The system stops letting the app watch; the next look
                // tries again.
                if !model.held {
                    continue;
                }
                model.held = false;
                model.lost_queued = false;
                sut.machine.borrow_mut().held = false;
                sut.inbox.post(Signal::WatchLost);
                sut.arrive();
            }
            Op::LostLater => {
                // A loss of a shortcut let go of before the app hears of it
                // cannot take away the one held after.
                if !model.held || model.lost_queued {
                    continue;
                }
                model.lost_queued = true;
                sut.machine.borrow_mut().lost_queued = true;
                sut.inbox.post(Signal::WatchLost);
            }
            Op::Press => {
                model.presses += 1;
                model.arrive();
                sut.inbox.post(Signal::Pressed);
                sut.arrive();
            }
            Op::Shoot => {
                if model.pending.is_none() {
                    model.pending = Some(false);
                }
                let events = sut.backend.capture();
                sut.count(events);
            }
            Op::TestCapture => {
                if model.pending.is_none() {
                    model.pending = Some(true);
                }
                let events = sut.backend.test();
                sut.count(events);
            }
            Op::Finish(ok) => {
                let Some(test) = model.pending.take() else {
                    continue;
                };
                if test {
                    model.tested += 1;
                } else if ok {
                    model.captured += 1;
                } else {
                    model.failed += 1;
                }
                model.arrive();
                sut.machine.borrow_mut().asked_captures = 0;
                let capture = if ok {
                    Capture {
                        image: Some(RgbaImage::new(4, 4)),
                        ..Capture::default()
                    }
                } else {
                    Capture {
                        step: "find-window".into(),
                        status: "missing".into(),
                        ..Capture::default()
                    }
                };
                sut.inbox.post(Signal::Captured(capture));
                sut.arrive();
            }
            Op::Allow(screen) => {
                let permission = if screen {
                    SCREEN_RECORDING
                } else {
                    ACCESSIBILITY
                };
                model.panel = (!model.has(permission)).then_some(permission);
                model.refresh();
                model.arrive();
                sut.backend.allow(permission);
                sut.arrive();
            }
            Op::PanelCheck => {
                // The panel's once-a-second look at its permission.
                if model.panel.is_some_and(|permission| model.has(permission)) {
                    model.panel = None;
                }
                model.arrive();
                sut.inbox.post(Signal::CheckHelper);
                sut.arrive();
            }
            Op::PanelDismissed => {
                model.panel = None;
                model.arrive();
                sut.inbox.post(Signal::HelperDismissed);
                sut.arrive();
            }
        }
        check(&model, &sut)?;
    }
    Ok(())
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(256))]

    #[test]
    fn a_shortcut_is_held_only_while_asked_for_and_allowed_one_capture_at_a_time_the_panel_follows_its_permission(
        ops in proptest::collection::vec(op(), 1..60),
    ) {
        run(ops)?;
    }
}

/// Regressions the property found in the Rust MacSnapShot, as plain cases
/// through the same model.
mod regressions {
    use super::*;

    /// A shortcut the system took away stays refused until the next look: asking
    /// for what is already asked for looks at nothing (it took the shortcut again).
    #[test]
    fn asking_for_the_same_text_setting_does_not_take_a_lost_shortcut_again() {
        run(vec![
            Op::SetPermissions {
                screen: true,
                accessibility: false,
            },
            Op::IncludeText(false),
            Op::Bind(0),
            Op::Refresh,
            Op::Lost,
            Op::IncludeText(false),
        ])
        .unwrap();
    }

    /// A loss macOS queued for a shortcut replaced before the app heard of
    /// it leaves the replacement held, and releasing it lets it go.
    #[test]
    fn a_stale_loss_does_not_take_away_the_replacement() {
        run(vec![
            Op::Bind(1),
            Op::LostLater,
            Op::Bind(2),
            Op::Press,
            Op::Release,
        ])
        .unwrap();
    }

    /// Nothing held is nothing let go of, however the shortcut is dropped.
    #[test]
    fn nothing_is_let_go_of_when_nothing_is_held() {
        run(vec![
            Op::SetPermissions {
                screen: false,
                accessibility: false,
            },
            Op::Bind(0),
            Op::Refresh,
            Op::Release,
            Op::Configure,
            Op::Bind(1),
            Op::Release,
        ])
        .unwrap();
    }

    /// Before the permissions are first read the shortcut is not refused for
    /// them, and the helper panel decides on what is allowed now.
    #[test]
    fn unread_permissions_do_not_block_the_shortcut_and_the_panel_reads_fresh() {
        run(vec![
            Op::Bind(0),
            Op::SetPermissions {
                screen: false,
                accessibility: false,
            },
            Op::Allow(true),
            Op::SetPermissions {
                screen: true,
                accessibility: true,
            },
            Op::PanelCheck,
            Op::Refresh,
        ])
        .unwrap();
    }
}
