//! The quit shortcut as a state machine over what the user's hands do: mod
//! and Q going down and up, Q auto-repeating (with X11's paired releases),
//! Q's release going unseen (macOS swallows it while Command is down), other
//! keys, the palette's Quit, `confirmQuit` changing, and time passing. The
//! model is the quit handler with its settings read answered at once, plus
//! the hold hint lingering after a release. After every step the quits, the
//! windows concealed, the hint, and which presses the window saw are the
//! model's. (Ported from mobile-qt's `tst_KeysQuitProp`.)

use std::cell::Cell;
use std::path::PathBuf;
use std::rc::Rc;

use hal_c2_shell::Launch;
use hal_c2_shell::commands::Commands;
use hal_c2_shell::controllers::keybindings::Keymap;
use hal_c2_shell::controllers::quit::{self, QuitController};
use hal_c2_shell::controllers::settings::Settings;
use hal_c2_shell::json::Json;
use hal_c2_shell::keybindings::qt;
use ljos::keys::{KeyEvent, Modifiers};
use proptest::prelude::*;
use serde_json::json;

use crate::{Hub, Window};

/// Time moves in steps of this; every deadline falls on one.
const TICK: u64 = 10;
const HOLD: u64 = quit::HOLD.as_millis() as u64;
const DOUBLE_PRESS: u64 = quit::DOUBLE_PRESS.as_millis() as u64;
const RELEASE_GRACE: u64 = quit::RELEASE_GRACE.as_millis() as u64;
const HINT_LINGER: u64 = quit::HINT_LINGER.as_millis() as u64;

#[derive(Clone, Copy, Debug, PartialEq)]
enum Mode {
    Hold,
    DoublePress,
    Direct,
}

/// What runs when the watchdog fires.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Watch {
    Release,
    Quit,
}

/// `confirmQuit` as set: a mode, or the old boolean.
#[derive(Clone, Copy, Debug)]
enum Setting {
    Mode(Mode),
    Bool(bool),
}

impl Setting {
    fn json(self) -> Json {
        match self {
            Setting::Mode(Mode::Hold) => json!("hold"),
            Setting::Mode(Mode::DoublePress) => json!("double-click"),
            Setting::Mode(Mode::Direct) => json!("direct"),
            Setting::Bool(b) => json!(b),
        }
    }

    fn resolved(self) -> Mode {
        match self {
            Setting::Bool(true) => Mode::Hold,
            Setting::Bool(false) => Mode::Direct,
            Setting::Mode(mode) => mode,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Key {
    Control,
    Q,
    A,
    W,
    Shift,
}

impl Key {
    fn code(self) -> i32 {
        match self {
            Key::Control => qt::KEY_CONTROL,
            Key::Q => qt::KEY_Q,
            Key::A => 0x41,
            Key::W => 0x57,
            Key::Shift => 0x0100_0020,
        }
    }
}

#[derive(Clone, Debug)]
struct Model {
    setting: Setting,
    now: u64,
    // The user's hands.
    modifier: bool,
    q: bool,
    // QuitHold's state.
    holding: bool,
    mode: Option<Mode>,
    notified: bool,
    armed: bool,
    quit_on_release: bool,
    held_since: u64,
    last_press_at: Option<u64>,
    last_repeat_at: Option<u64>,
    repeat_cadence: u64,
    watch: Option<(u64, Watch)>,
    // The hint: which mode's, while it shows, and when a released hold's goes.
    hint: Option<Mode>,
    linger_at: Option<u64>,
    quits: u32,
    conceals: u32,
}

impl Model {
    fn new(now: u64) -> Model {
        Model {
            setting: Setting::Mode(Mode::Hold),
            now,
            modifier: false,
            q: false,
            holding: false,
            mode: None,
            notified: false,
            armed: false,
            quit_on_release: false,
            held_since: 0,
            last_press_at: None,
            last_repeat_at: None,
            repeat_cadence: 0,
            watch: None,
            hint: None,
            linger_at: None,
            quits: 0,
            conceals: 0,
        }
    }

    fn start_watch(&mut self, ms: u64, what: Watch) {
        self.watch = Some((self.now + ms, what));
    }

    fn show_hint(&mut self, mode: Mode) {
        self.linger_at = None;
        self.hint = Some(mode);
    }

    fn hide_hint(&mut self) {
        if self.hint == Some(Mode::DoublePress) {
            self.hint = None;
        } else {
            self.linger_at = Some(self.now + HINT_LINGER);
        }
    }

    fn release(&mut self, keep_double_press_hint: bool) {
        if !self.holding && !self.notified {
            return;
        }
        let keep_hint =
            keep_double_press_hint && self.mode == Some(Mode::DoublePress) && self.notified;
        self.holding = false;
        self.armed = false;
        self.quit_on_release = false;
        self.last_repeat_at = None;
        self.repeat_cadence = 0;
        if keep_hint {
            return;
        }
        self.mode = None;
        self.watch = None;
        if self.notified {
            self.notified = false;
            self.hide_hint();
        }
    }

    fn quit_now(&mut self) {
        self.release(false);
        self.last_press_at = None;
        self.quits += 1;
    }

    fn quit_after_quiet_period(&mut self) {
        self.start_watch(RELEASE_GRACE.max(self.repeat_cadence * 2), Watch::Quit);
    }

    /// A key press; whether the window never sees it.
    fn key_down(&mut self, key: Key, modifier: bool, shift: bool, auto_repeat: bool) -> bool {
        let is_q = key == Key::Q;
        if auto_repeat && modifier && is_q {
            self.repeat_cadence = self.now - self.last_repeat_at.unwrap_or(self.held_since);
            self.last_repeat_at = Some(self.now);
        }
        if self.quit_on_release {
            if is_q {
                self.quit_after_quiet_period();
            }
            return true;
        }
        if !modifier || shift || !is_q {
            if key == Key::Control && !shift {
                return false;
            }
            if !auto_repeat {
                self.last_press_at = None;
                self.release(false);
            }
            return false;
        }
        if auto_repeat {
            if self.mode == Some(Mode::Hold) && self.armed && self.now - self.held_since >= HOLD {
                self.armed = false;
                self.quit_on_release = true;
                self.conceals += 1;
                self.quit_after_quiet_period();
            }
            return true;
        }
        let previous = self.last_press_at.replace(self.now);
        if self.holding || self.notified {
            self.release(false);
        }
        if previous.is_some_and(|at| self.now - at <= DOUBLE_PRESS) {
            self.quit_now();
            return true;
        }
        let resolved = self.setting.resolved();
        if resolved == Mode::Direct {
            self.quit_now();
            return true;
        }
        self.holding = true;
        self.held_since = self.now;
        self.mode = Some(resolved);
        self.notified = true;
        self.show_hint(resolved);
        if resolved == Mode::DoublePress {
            self.start_watch(DOUBLE_PRESS, Watch::Release);
        } else {
            self.armed = true;
            self.start_watch(HOLD + RELEASE_GRACE, Watch::Release);
        }
        true
    }

    fn key_up(&mut self, key: Key) {
        if key == Key::Q {
            let should_quit = self.quit_on_release;
            self.release(true);
            if should_quit {
                self.quit_now();
            }
        } else if key == Key::Control {
            if self.quit_on_release {
                self.quit_after_quiet_period();
            } else {
                self.release(true);
            }
        }
    }

    /// One tick: the watchdog, then the hint, if due.
    fn tick(&mut self) {
        self.now += TICK;
        if let Some((at, what)) = self.watch
            && at <= self.now
        {
            self.watch = None;
            match what {
                Watch::Release => self.release(false),
                Watch::Quit => self.quit_now(),
            }
        }
        if self.linger_at.is_some_and(|at| at <= self.now) {
            self.linger_at = None;
            self.hint = None;
        }
    }
}

#[derive(Clone, Debug)]
enum Op {
    ModDown,
    ModUp,
    QDown {
        shift: bool,
    },
    QRepeat,
    HoldQ {
        delay: u64,
        cadence: u64,
        duration: u64,
    },
    QUp {
        unseen: bool,
    },
    Other {
        key: Key,
        auto_repeat: bool,
    },
    Advance(u64),
    SetMode(Setting),
    PaletteQuit,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => Just(Op::ModDown),
        1 => Just(Op::ModUp),
        2 => prop_oneof![5 => Just(false), 1 => Just(true)].prop_map(|shift| Op::QDown { shift }),
        1 => Just(Op::QRepeat),
        2 => (
            20u64..=60,
            prop_oneof![4 => 3u64..=5, 1 => 6u64..=40],
            0u64..=250,
        )
            .prop_map(|(delay, cadence, duration)| Op::HoldQ {
                delay: delay * TICK,
                cadence: cadence * TICK,
                duration: duration * TICK,
            }),
        1 => prop_oneof![4 => Just(false), 1 => Just(true)].prop_map(|unseen| Op::QUp { unseen }),
        1 => (
            prop_oneof![Just(Key::A), Just(Key::W), Just(Key::Shift)],
            prop_oneof![4 => Just(false), 1 => Just(true)],
        )
            .prop_map(|(key, auto_repeat)| Op::Other { key, auto_repeat }),
        2 => prop_oneof![3 => 1u64..10, 2 => 10u64..70, 1 => 70u64..200].prop_map(Op::Advance),
        1 => prop_oneof![
            Just(Setting::Mode(Mode::Hold)),
            Just(Setting::Mode(Mode::DoublePress)),
            Just(Setting::Mode(Mode::Direct)),
            Just(Setting::Bool(true)),
            Just(Setting::Bool(false)),
        ]
        .prop_map(Op::SetMode),
        1 => Just(Op::PaletteQuit),
    ]
}

struct World {
    hub: Hub,
    window: Window,
    quits: Rc<Cell<u32>>,
    conceals: Rc<Cell<u32>>,
    model: Model,
}

impl World {
    fn new(case: u64) -> World {
        let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"))
            .join("hub-quit-parity")
            .join(case.to_string());
        let _ = std::fs::remove_dir_all(&dir);
        let hub = Hub::with(Launch {
            config_dir: Some(dir),
            ..Launch::default()
        });
        Keymap::of(&hub.engine).set_mac(&hub.engine, false);
        let quits = Rc::new(Cell::new(0));
        let conceals = Rc::new(Cell::new(0));
        let (q, c) = (quits.clone(), conceals.clone());
        hub.with_controller::<QuitController, _>(|quit, _| {
            quit.on_quit(move |_| q.set(q.get() + 1));
            quit.on_conceal(move |_| c.set(c.get() + 1));
        });
        let window = hub.window();
        let now = window.now().as_micros() / 1000;
        World {
            hub,
            window,
            quits,
            conceals,
            model: Model::new(now),
        }
    }

    /// Sends a key to the window as the platform would; whether the quit
    /// shortcut took it from the window.
    fn send(&self, press: bool, key: Key, modifier: bool, shift: bool, auto_repeat: bool) -> bool {
        let mut modifiers = Modifiers::empty();
        if modifier {
            modifiers |= Modifiers::CONTROL;
        }
        if shift {
            modifiers |= Modifiers::SHIFT;
        }
        let ev = if press {
            KeyEvent::press(key.code())
        } else {
            KeyEvent::release(key.code())
        };
        let ev = ev.with_modifiers(modifiers);
        self.window
            .key(&if auto_repeat { ev.repeated() } else { ev })
    }

    fn advance(&mut self, ticks: u64) {
        for _ in 0..ticks {
            self.model.tick();
            self.hub.advance(TICK);
        }
    }

    fn hint(&self) -> String {
        self.hub.published("quitHint")["message"]
            .as_str()
            .unwrap_or_default()
            .to_string()
    }

    fn check(&self) {
        assert_eq!(self.quits.get(), self.model.quits, "quits");
        assert_eq!(
            self.conceals.get(),
            self.model.conceals,
            "windows concealed"
        );
        let key = Keymap::of(&self.hub.engine).key_label("mod+q");
        let hint = match self.model.hint {
            None => String::new(),
            Some(Mode::Hold) => format!("Hold {key} or press twice to quit"),
            Some(_) => format!("Press {key} again to quit"),
        };
        assert_eq!(self.hint(), hint, "hint");
    }

    /// A press the model works out first, its answer checked against the
    /// window's.
    fn press(&mut self, key: Key, shift: bool, auto_repeat: bool) {
        let modifier = self.model.modifier;
        let consumed = self.model.key_down(key, modifier, shift, auto_repeat);
        assert_eq!(
            self.send(true, key, modifier, shift, auto_repeat),
            consumed,
            "{key:?} pressed"
        );
        self.check();
    }

    fn step(&mut self, op: Op) {
        match op {
            Op::ModDown => {
                if self.model.modifier {
                    return;
                }
                let consumed = self.model.key_down(Key::Control, true, false, false);
                self.model.modifier = true;
                assert_eq!(self.send(true, Key::Control, true, false, false), consumed);
                self.check();
            }
            Op::ModUp => {
                if !self.model.modifier {
                    return;
                }
                self.model.modifier = false;
                self.model.key_up(Key::Control);
                self.send(false, Key::Control, false, false, false);
                self.check();
            }
            Op::QDown { shift } => {
                if self.model.q {
                    return;
                }
                self.press(Key::Q, shift, false);
                self.model.q = true;
            }
            Op::QRepeat => {
                if !self.model.q {
                    return;
                }
                let modifier = self.model.modifier;
                let consumed = self.model.key_down(Key::Q, modifier, false, true);
                self.send(false, Key::Q, modifier, false, true);
                assert_eq!(self.send(true, Key::Q, modifier, false, true), consumed);
                self.check();
            }
            Op::HoldQ {
                delay,
                cadence,
                duration,
            } => {
                if !self.model.q {
                    self.press(Key::Q, false, false);
                    self.model.q = true;
                }
                let (mut at, mut last) = (delay, 0);
                while at <= duration {
                    self.advance((at - last) / TICK);
                    let modifier = self.model.modifier;
                    let consumed = self.model.key_down(Key::Q, modifier, false, true);
                    self.send(false, Key::Q, modifier, false, true);
                    assert_eq!(self.send(true, Key::Q, modifier, false, true), consumed);
                    self.check();
                    last = at;
                    at += cadence;
                }
                // Q stays down until the hold's end, repeats or not: what
                // follows comes `duration` after the hold began.
                self.advance((duration - last) / TICK);
                self.check();
            }
            Op::QUp { unseen } => {
                if !self.model.q {
                    return;
                }
                let modifier = self.model.modifier;
                self.model.q = false;
                if !unseen {
                    self.model.key_up(Key::Q);
                    self.send(false, Key::Q, modifier, false, false);
                }
                self.check();
            }
            Op::Other { key, auto_repeat } => {
                let shift = key == Key::Shift;
                self.press(key, shift, auto_repeat);
            }
            Op::Advance(ticks) => {
                self.advance(ticks);
                self.check();
            }
            Op::SetMode(setting) => {
                self.model.setting = setting;
                assert!(Settings::of(&self.hub.engine).write_device(
                    &self.hub.engine,
                    "confirmQuit",
                    setting.json()
                ));
                self.check();
            }
            Op::PaletteQuit => {
                self.model.quit_now();
                assert!(Commands::of(&self.hub.engine).run(&self.hub.engine, quit::QUIT));
                self.check();
            }
        }
    }
}

thread_local! {
    static CASE: Cell<u64> = const { Cell::new(0) };
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 64, ..ProptestConfig::default() })]

    #[test]
    fn the_quit_shortcut_quits_conceals_and_hints_as_the_hold_does(
        ops in proptest::collection::vec(op(), 1..40),
    ) {
        let case = CASE.with(|c| { c.set(c.get() + 1); c.get() });
        let mut world = World::new(case);
        for op in ops {
            world.step(op);
        }
    }
}
