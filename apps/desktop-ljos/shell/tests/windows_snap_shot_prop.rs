//! Snap Shot on Windows (`WindowsSnapShot`) on a fake Windows. Shortcuts are
//! bound, refused, released and lost; the shortcut is pressed with and
//! without a window and over a cue; grabs answer, fail, overrun their
//! deadline and answer late, even with an answer posted before the deadline
//! and looked at after it, or after the next capture started. At most one
//! shortcut is held, and only while asked for; at most one grab runs; a
//! capture's deadline is set while it runs and cancelled when it ends; every
//! press that starts or refuses a capture is answered exactly once, a late
//! answer is never attached, and a capture plays only the cue the user chose.
//! The port of mobile-qt's tests/prop/tst_WindowsSnapShotProp.cpp.

use std::cell::RefCell;
use std::rc::Rc;

use hal_c2_shell::snap_shot::mac::{MAX_HEIGHT, MAX_WIDTH, Rect};
use hal_c2_shell::snap_shot::windows::{
    self, Grab, Inbox, Signal, Window, WindowsSnapShot, WindowsSystem,
};
use hal_c2_shell::snap_shot::{Backend, Event};
use image::{Rgba, RgbaImage};
use proptest::prelude::*;
use serde_json::{Value, json};

fn shortcut_at(index: usize) -> Value {
    [
        json!({"kind": "both-shift-keys"}),
        json!({"kind": "modifier-pair", "modifier": "alt"}),
        json!({"key": "k", "ctrlKey": true}),
    ][index]
        .clone()
}

/// What Windows is doing, for the fake to read and the check to compare.
#[derive(Default)]
struct Machine {
    has_window: bool,
    refuses: bool,
    animations: bool,
    cue: bool,
    running: bool,
    cancelled: bool,
    hot_key: bool,
    watching: bool,
    wrong: bool,
    flashes: usize,
    flights: usize,
}

impl Machine {
    fn take(&mut self) -> bool {
        if self.hot_key || self.watching {
            self.wrong = true;
        }
        if self.refuses {
            return false;
        }
        self.hot_key = true;
        true
    }
}

struct FakeWindows(Rc<RefCell<Machine>>);

impl WindowsSystem for FakeWindows {
    fn foreground(&mut self) -> Option<Window> {
        self.0.borrow().has_window.then(|| Window {
            id: 1,
            title: "t".into(),
            bounds: Rect::new(0, 0, 10, 10),
            program: "C:\\a.exe".into(),
        })
    }
    fn grab(&mut self, _bounds: Rect) -> Grab {
        let mut machine = self.0.borrow_mut();
        if machine.running {
            machine.wrong = true;
        }
        machine.running = true;
        machine.cancelled = false;
        Grab::Later
    }
    fn grabbing(&self) -> bool {
        self.0.borrow().running
    }
    fn cancel_grab(&mut self) {
        self.0.borrow_mut().cancelled = true;
    }
    fn hold_hot_key(&mut self, _modifiers: u32, _key: u32) -> bool {
        self.0.borrow_mut().take()
    }
    fn release_hot_key(&mut self) {
        self.0.borrow_mut().hot_key = false;
    }
    fn can_hold_hot_key(&mut self, _modifiers: u32, _key: u32) -> bool {
        !self.0.borrow().refuses
    }
    fn watch_pair(&mut self, _left: u32, _right: u32) -> bool {
        let mut machine = self.0.borrow_mut();
        let taken = machine.take();
        if taken {
            machine.hot_key = false;
            machine.watching = true;
        }
        taken
    }
    fn stop_watching(&mut self) {
        self.0.borrow_mut().watching = false;
    }
    fn can_watch_pair(&mut self, _left: u32, _right: u32) -> bool {
        !self.0.borrow().refuses
    }
    fn animations_enabled(&self) -> bool {
        self.0.borrow().animations
    }
    fn flash(&mut self, _bounds: Rect, _animated: bool) {
        self.0.borrow_mut().flashes += 1;
    }
    fn fly(&mut self, _image: &RgbaImage, _bounds: Rect, _flash: bool) {
        self.0.borrow_mut().flights += 1;
    }
    fn cue_showing(&self) -> bool {
        self.0.borrow().cue
    }
    fn play(&mut self, _sound: &str) {}
}

#[derive(Clone, Debug)]
enum Op {
    SetWindow(bool),
    SetRefuses(bool),
    SetSystem {
        animations: bool,
        cue: bool,
    },
    SetCues {
        flash: bool,
        animations: bool,
    },
    Bind(usize),
    Release,
    /// The keyboard hook stops; a chord is not held by one.
    Lost,
    Press,
    /// The capture's deadline passes: the timer the backend set fires.
    Expire,
    /// The grab ends, with a picture (big or not) or a failure.
    Answer {
        ok: bool,
        big: bool,
    },
    /// The grab ends and posts its answer, which waits for the app's next
    /// look at its inbox.
    Reply {
        ok: bool,
        big: bool,
    },
    /// The app looks at its inbox.
    Look,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        any::<bool>().prop_map(Op::SetWindow),
        any::<bool>().prop_map(Op::SetRefuses),
        (any::<bool>(), any::<bool>())
            .prop_map(|(animations, cue)| Op::SetSystem { animations, cue }),
        (any::<bool>(), any::<bool>())
            .prop_map(|(flash, animations)| Op::SetCues { flash, animations }),
        (0usize..3).prop_map(Op::Bind),
        (0usize..3).prop_map(Op::Bind),
        Just(Op::Release),
        Just(Op::Lost),
        Just(Op::Press),
        Just(Op::Press),
        Just(Op::Press),
        Just(Op::Expire),
        (any::<bool>(), any::<bool>()).prop_map(|(ok, big)| Op::Answer { ok, big }),
        (any::<bool>(), any::<bool>()).prop_map(|(ok, big)| Op::Answer { ok, big }),
        (any::<bool>(), any::<bool>()).prop_map(|(ok, big)| Op::Reply { ok, big }),
        Just(Op::Look),
    ]
}

struct Model {
    has_window: bool,
    refuses: bool,
    system_animations: bool,
    cue: bool,
    flash: bool,
    animations: bool,
    bound: Option<usize>,
    held: bool,
    capturing: bool,
    running: bool,
    /// The answer posted and not yet looked at: whether it has a picture.
    queued: Option<bool>,
    attached: usize,
    failed: usize,
    flashes: usize,
    flights: usize,
}

struct Sut {
    machine: Rc<RefCell<Machine>>,
    backend: WindowsSnapShot,
    inbox: Inbox,
    attached: usize,
    failed: usize,
    too_big: usize,
    /// The deadline timer the backend set and has not cancelled.
    timer: Option<u64>,
}

impl Sut {
    fn new() -> Sut {
        let machine = Rc::new(RefCell::new(Machine {
            has_window: true,
            animations: true,
            ..Machine::default()
        }));
        // The one way to an Inbox is the factory `create` hands one to.
        let held = Rc::new(RefCell::new(None));
        let sink = held.clone();
        windows::set_factory(Some(Rc::new(move |inbox: Inbox| {
            *sink.borrow_mut() = Some(inbox);
            None
        })));
        hal_c2_shell::snap_shot::set_environment(Some(
            [("OS".to_owned(), "Windows_NT".to_owned())].into(),
        ));
        let _ = windows::create();
        windows::set_factory(None);
        hal_c2_shell::snap_shot::set_environment(None);
        let inbox = held.borrow_mut().take().expect("create asked for a system");
        Sut {
            backend: WindowsSnapShot::new(Box::new(FakeWindows(machine.clone())), inbox.clone()),
            machine,
            inbox,
            attached: 0,
            failed: 0,
            too_big: 0,
            timer: None,
        }
    }

    fn count(&mut self, events: Vec<Event>) {
        for event in events {
            match event {
                Event::Captured(captured) => {
                    self.attached += 1;
                    if captured.image.width() > MAX_WIDTH || captured.image.height() > MAX_HEIGHT {
                        self.too_big += 1;
                    }
                }
                Event::Failed(_) => self.failed += 1,
                Event::After { token, .. } => {
                    assert!(self.timer.is_none(), "one deadline at a time");
                    self.timer = Some(token);
                }
                Event::Cancel(token) if self.timer == Some(token) => self.timer = None,
                _ => {}
            }
        }
    }

    fn arrive(&mut self) {
        let events = self.backend.arrive();
        self.count(events);
    }
}

fn check(model: &Model, sut: &Sut) -> Result<(), TestCaseError> {
    let machine = sut.machine.borrow();
    prop_assert!(!machine.wrong, "one shortcut or one grab at a time");
    prop_assert_eq!(sut.too_big, 0, "a picture is shrunk to the limit");
    prop_assert_eq!(machine.hot_key || machine.watching, model.held);
    let shortcut = sut.backend.shortcut();
    prop_assert_eq!(shortcut.registered, model.held);
    // A shortcut wanted and not held says why.
    if model.bound.is_some() && !model.held {
        prop_assert!(!shortcut.message.is_empty());
    }
    prop_assert_eq!(sut.backend.capturing(), model.capturing);
    prop_assert_eq!(machine.running, model.running);
    prop_assert_eq!(
        sut.timer.is_some(),
        model.capturing,
        "a deadline while capturing"
    );
    prop_assert_eq!(sut.attached, model.attached);
    prop_assert_eq!(sut.failed, model.failed);
    prop_assert_eq!(machine.flashes, model.flashes);
    prop_assert_eq!(machine.flights, model.flights);
    Ok(())
}

impl Model {
    /// The grab's answer reaches the app; without a capture waiting it is a
    /// late one.
    fn answer(&mut self, ok: bool) {
        if !self.capturing {
            return;
        }
        self.capturing = false;
        if !ok {
            self.failed += 1;
        } else {
            self.attached += 1;
            if self.animations && self.system_animations {
                self.flights += 1;
            } else if self.flash {
                self.flashes += 1;
            }
        }
    }
}

/// What a grab posts when it ends.
fn answer(ok: bool, big: bool) -> Signal {
    if ok {
        let width = if big { 5000 } else { 10 };
        Signal::Grabbed(Some(RgbaImage::from_pixel(width, 10, Rgba([0, 0, 0, 255]))))
    } else {
        Signal::GrabFailed
    }
}

fn run(ops: Vec<Op>) -> Result<(), TestCaseError> {
    let mut sut = Sut::new();
    let mut model = Model {
        has_window: true,
        refuses: false,
        system_animations: true,
        cue: false,
        flash: true,
        animations: true,
        bound: None,
        held: false,
        capturing: false,
        running: false,
        queued: None,
        attached: 0,
        failed: 0,
        flashes: 0,
        flights: 0,
    };
    for op in ops {
        match op {
            Op::SetWindow(on) => {
                model.has_window = on;
                sut.machine.borrow_mut().has_window = on;
            }
            Op::SetRefuses(on) => {
                model.refuses = on;
                sut.machine.borrow_mut().refuses = on;
            }
            Op::SetSystem { animations, cue } => {
                model.system_animations = animations;
                model.cue = cue;
                let mut machine = sut.machine.borrow_mut();
                machine.animations = animations;
                machine.cue = cue;
            }
            Op::SetCues { flash, animations } => {
                model.flash = flash;
                model.animations = animations;
                sut.backend.set_cues(flash, animations);
            }
            Op::Bind(index) => {
                model.bound = Some(index);
                model.held = !model.refuses;
                let trigger = sut.backend.trigger(&shortcut_at(index)).expect("a trigger");
                let events = sut.backend.bind(&trigger);
                sut.count(events);
            }
            Op::Release => {
                model.bound = None;
                model.held = false;
                let events = sut.backend.release();
                sut.count(events);
            }
            Op::Lost => {
                if model.bound.is_some_and(|bound| bound != 2) {
                    model.held = false;
                }
                if let Some(ok) = model.queued.take() {
                    model.answer(ok);
                }
                sut.inbox.post(Signal::WatchLost);
                sut.arrive();
            }
            Op::Press => {
                if !model.capturing && !model.cue {
                    if !model.has_window || model.running {
                        model.failed += 1;
                    } else {
                        model.capturing = true;
                        model.running = true;
                    }
                }
                let events = sut.backend.capture();
                sut.count(events);
            }
            Op::Expire => {
                // Only a timer the backend set can fire.
                let Some(token) = sut.timer.take() else {
                    continue;
                };
                // An answer posted before the deadline is not attached.
                model.queued = None;
                if model.capturing {
                    model.capturing = false;
                    model.failed += 1;
                }
                let events = sut.backend.timeout(token);
                sut.count(events);
            }
            Op::Reply { ok, big } => {
                if !model.running || sut.machine.borrow().cancelled {
                    continue;
                }
                model.running = false;
                model.queued = Some(ok);
                sut.machine.borrow_mut().running = false;
                sut.inbox.post(answer(ok, big));
            }
            Op::Look => {
                if let Some(ok) = model.queued.take() {
                    model.answer(ok);
                }
                sut.arrive();
            }
            Op::Answer { ok, big } => {
                if !model.running {
                    continue;
                }
                model.running = false;
                model.answer(ok);
                // The grab ends; what the native one drops once cancelled is
                // dropped here too.
                let dropped = {
                    let mut machine = sut.machine.borrow_mut();
                    machine.running = false;
                    machine.cancelled
                };
                if !dropped {
                    sut.inbox.post(answer(ok, big));
                    sut.arrive();
                }
            }
        }
        check(&model, &sut)?;
    }
    Ok(())
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(256))]

    #[test]
    fn one_shortcut_held_while_asked_for_one_grab_at_a_time_each_capture_answered_once(
        ops in proptest::collection::vec(op(), 1..60),
    ) {
        run(ops)?;
    }
}

/// Answers that miss their capture, as plain cases through the same model.
mod regressions {
    use super::*;

    /// An answer posted before the deadline and looked at after it is
    /// dropped: the capture fails once, with nothing attached.
    #[test]
    fn an_answer_looked_at_after_the_deadline_is_dropped() {
        run(vec![
            Op::Press,
            Op::Reply {
                ok: true,
                big: false,
            },
            Op::Expire,
            Op::Look,
        ])
        .unwrap();
    }

    /// The answer of a grab that timed out does not become the next
    /// capture's picture.
    #[test]
    fn a_timed_out_grabs_answer_is_not_the_next_captures_picture() {
        run(vec![
            Op::Press,
            Op::Reply {
                ok: true,
                big: false,
            },
            Op::Expire,
            Op::Press,
            Op::Look,
            Op::Answer {
                ok: true,
                big: false,
            },
        ])
        .unwrap();
    }
}
