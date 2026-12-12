//! What mobile-qt's scanner tests held that `scanner.rs` does not
//! (tst_Scanner, tst_ScannerRegression, tst_ScannerProp): the codes
//! the scanner refuses, the camera that runs only while the screen
//! shows and the app is in front, a camera that does not start or
//! stops, a frame read across any of those, and the whole against a
//! model of its camera.
//!
//! One difference is by design: the C++ scanner also waited for the
//! preview's sink before it started the camera; here a camera runs
//! from the open, and the sink the screen makes after it
//! (`scanner.preview`, scanner.rs) is handed to the running camera
//! (`ScanCamera::set_sink`).
//!
//! What a pairing code asks the app to do is read at the bridge: the
//! action is taken before Pairing sees it, as the C++ interceptor
//! took it.

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::sync::mpsc;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use hal_c2_mc::pairing::{Outcome, Pairing as Exchanged};
use hal_c2_mobile::pairing;
use hal_c2_mobile::qr_reader::{self, Frame, FrameFormat};
use hal_c2_mobile::scan_camera::{
    Access, Answered, Failure, OnFailed, OnFrame, ScanCamera, set_camera,
};
use hal_c2_mobile::scanner::{Scanner, set_reader};
use hal_c2_shell::Launch;
use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::{Connection, Mc};
use hal_c2_shell::saved_environments::MemorySecretStore;
use hal_c2_shell::streams::Pump;
use ljos::prelude::{ApplicationState, ObjectId};
use ljos::testing::TestWindow;
use ljos::{App, Engine};
use proptest::prelude::*;
use qrcodegen::{QrCode, QrCodeEcc};
use serde_json::json;

const LINK: &str = "https://devbox.tailnet.ts.net/pair#token=Zm9vYmFyYmF6cXV4MTIzNDU2Nzg5MA";
const TOKEN: &str = "Zm9vYmFyYmF6cXV4MTIzNDU2Nzg5MA";
/// Another machine's code: which run a pairing came from.
const OTHER_LINK: &str = "https://studio.tailnet.ts.net/pair#token=cXV4YmF6YmFyZm9vOTg3NjU0MzIxMA";
const MENU: &str = "https://example.com/menu";

const STOPPED: &str = "The camera cannot be used right now. Another app may be using it: close that app and try again, or go back and enter the pairing link.";
const NO_CAMERA: &str = "This device has no camera. Go back and enter the pairing link instead.";
const NOT_A_PAIRING_CODE: &str = "That is not a HAL-C2 pairing code.";

/// A camera the test drives, as mobile-qt's FakeCamera.
#[derive(Default)]
struct FakeCamera {
    /// What the system holds of the app's access.
    held: Cell<Access>,
    /// Whether the system's question waits for the user's answer
    /// ([`FakeCamera::reply`]); else it answers with `answer`.
    defer: Cell<bool>,
    answer: Cell<Access>,
    pending: RefCell<Option<Answered>>,
    asked: Cell<usize>,
    settings_opened: Cell<usize>,
    /// What starting the camera comes to.
    fault: Cell<Option<Failure>>,
    /// How often it was started.
    attempts: Cell<usize>,
    in_use: Cell<bool>,
    on_frame: RefCell<Option<OnFrame>>,
    failed: RefCell<Option<OnFailed>>,
    /// The last run's frame callback, kept past its stop: a frame the
    /// camera had on its way as it stopped.
    stale_frame: RefCell<Option<OnFrame>>,
    /// Failures told on a later turn than the start.
    due: RefCell<Vec<(OnFailed, Failure)>>,
    /// How many frames reached the scanner.
    delivered: Cell<u64>,
}

impl FakeCamera {
    fn asking(&self) -> bool {
        self.pending.borrow().is_some()
    }

    /// The user answers the system's question.
    fn reply(&self, engine: &Engine, access: Access) {
        self.held.set(access);
        let pending = self.pending.borrow_mut().take();
        if let Some(answered) = pending {
            answered(engine, access);
        }
    }

    /// The camera stops by itself.
    fn fail(&self, engine: &Engine, failure: Failure) {
        // The callback stops the camera, which takes the callbacks
        // back: hand it a clone, not the borrowed cell.
        let failed = self.failed.borrow().clone();
        if let Some(failed) = failed {
            failed(engine, failure);
        }
    }

    fn show(&self, engine: &Engine, frame: Frame) {
        let on_frame = self.on_frame.borrow().clone();
        if let Some(on_frame) = on_frame {
            self.delivered.set(self.delivered.get() + 1);
            on_frame(engine, frame);
        }
    }

    /// A frame from before the camera stopped lands.
    fn show_late(&self, engine: &Engine, frame: Frame) {
        let on_frame = self.stale_frame.borrow().clone();
        if let Some(on_frame) = on_frame {
            self.delivered.set(self.delivered.get() + 1);
            on_frame(engine, frame);
        }
    }

    /// Tells what a camera that did not start has to say.
    fn deliver(&self, engine: &Engine) -> bool {
        let due = std::mem::take(&mut *self.due.borrow_mut());
        let any = !due.is_empty();
        for (failed, failure) in due {
            failed(engine, failure);
        }
        any
    }
}

impl ScanCamera for FakeCamera {
    fn access(&self, _engine: &Engine) -> Access {
        self.held.get()
    }

    fn request_access(&self, engine: &Engine, answered: Answered) {
        self.asked.set(self.asked.get() + 1);
        if self.defer.get() {
            *self.pending.borrow_mut() = Some(answered);
        } else {
            self.held.set(self.answer.get());
            answered(engine, self.answer.get());
        }
    }

    fn start(
        &self,
        _engine: &Engine,
        _sink: Option<ObjectId>,
        on_frame: OnFrame,
        failed: OnFailed,
    ) {
        self.attempts.set(self.attempts.get() + 1);
        self.in_use.set(true);
        *self.stale_frame.borrow_mut() = Some(on_frame.clone());
        *self.on_frame.borrow_mut() = Some(on_frame);
        *self.failed.borrow_mut() = Some(failed.clone());
        if let Some(failure) = self.fault.get() {
            self.due.borrow_mut().push((failed, failure));
        }
    }

    fn stop(&self) {
        self.in_use.set(false);
        *self.on_frame.borrow_mut() = None;
        *self.failed.borrow_mut() = None;
    }

    fn open_settings(&self, _engine: &Engine) {
        self.settings_opened.set(self.settings_opened.get() + 1);
    }
}

/// The scanner's reader, held by the test: a reading taken while held
/// waits until [`Gate::release`], so it is in flight across what the
/// test does meanwhile. A held reading parks a thread of `ljos::task`'s
/// compute pool, which is two to four threads for the whole test
/// binary, and its answer is a promise the window's `advance` waits
/// for: see [`Phone::wait_for`].
#[derive(Default)]
struct Gate {
    state: Mutex<Held>,
    /// Signalled when the gate opens and when a reading reaches it.
    changed: Condvar,
}

#[derive(Default)]
struct Held {
    held: bool,
    /// Readings waiting at the gate.
    waiting: u64,
}

impl Gate {
    fn reader(gate: Arc<Gate>) -> hal_c2_mobile::scanner::Reader {
        Arc::new(move |picture| {
            let mut state = gate.state.lock().unwrap();
            if state.held {
                state.waiting += 1;
                gate.changed.notify_all();
                while state.held {
                    state = gate.changed.wait(state).unwrap();
                }
                state.waiting -= 1;
            }
            drop(state);
            qr_reader::read(picture)
        })
    }

    fn hold(&self) {
        self.state.lock().unwrap().held = true;
    }

    fn is_held(&self) -> bool {
        self.state.lock().unwrap().held
    }

    fn release(&self) {
        self.state.lock().unwrap().held = false;
        self.changed.notify_all();
    }

    /// Blocks until `count` readings wait at the gate. One reaches it
    /// once a compute thread is free, which other tests' held readings
    /// can delay; a minute without is a hang (a reading never
    /// spawned), and fails as one.
    fn until_waiting(&self, count: u64) {
        let hung = Instant::now() + Duration::from_secs(60);
        let mut state = self.state.lock().unwrap();
        while state.waiting < count {
            let left = hung.saturating_duration_since(Instant::now());
            assert!(
                !left.is_zero(),
                "{count} reading(s) never reached the gate, {} did",
                state.waiting
            );
            state = self.changed.wait_timeout(state, left).unwrap().0;
        }
    }
}

fn nv12(width: usize, height: usize, data: Vec<u8>) -> Frame {
    Frame {
        format: FrameFormat::Nv12,
        width,
        height,
        planes: vec![(data, width), (vec![128; width * height / 2], width)],
    }
}

/// The frame of `texts`' codes side by side, in gray.
fn frame_of(texts: &[&str]) -> Frame {
    let (quiet, scale) = (4usize, 6usize);
    let codes: Vec<QrCode> = texts
        .iter()
        .map(|text| QrCode::encode_text(text, QrCodeEcc::Medium).unwrap())
        .collect();
    let spans: Vec<usize> = codes
        .iter()
        .map(|code| (code.size() as usize + quiet * 2) * scale)
        .collect();
    let (width, height) = (spans.iter().sum::<usize>(), *spans.iter().max().unwrap());
    let mut data = vec![255u8; width * height];
    let mut left = 0;
    for (code, span) in codes.iter().zip(&spans) {
        let modules = code.size() as usize;
        for y in 0..modules {
            for x in 0..modules {
                if code.get_module(x as i32, y as i32) {
                    for dy in 0..scale {
                        for dx in 0..scale {
                            data[((y + quiet) * scale + dy) * width
                                + left
                                + (x + quiet) * scale
                                + dx] = 0;
                        }
                    }
                }
            }
        }
        left += span;
    }
    nv12(width & !1, height & !1, {
        // Even sides, as a camera's planes are.
        let (w, h) = (width & !1, height & !1);
        let mut even = Vec::with_capacity(w * h);
        for y in 0..h {
            even.extend_from_slice(&data[y * width..y * width + w]);
        }
        even
    })
}

/// A desk with no code on it.
fn desk() -> Frame {
    nv12(320, 240, vec![200; 320 * 240])
}

struct Phone {
    engine: Engine,
    window: TestWindow,
    root: ObjectId,
    streams: Pump,
    camera: Rc<FakeCamera>,
    gate: Arc<Gate>,
    /// What the scanner asked the app to pair with: the link's token.
    paired: Rc<RefCell<Vec<String>>>,
    _home: tempfile::TempDir,
}

impl Phone {
    fn start(name: &str) -> Phone {
        let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let data = home.path().join("data");
        let camera = Rc::new(FakeCamera::default());
        camera.defer.set(true);
        let engine = App::new(name)
            .register(hal_c2_mobile::register)
            .source(hal_c2_mobile::pack())
            .root("Main")
            .build_engine();
        hal_c2_shell::controllers::saved_environments::set_secret_store(
            &engine,
            Rc::new(MemorySecretStore::default()),
        );
        hal_c2_shell::controllers::saved_environments::set_data_dir(&engine, Some(data.clone()));
        set_camera(&engine, camera.clone());
        let gate = Arc::new(Gate::default());
        set_reader(&engine, Gate::reader(gate.clone()));
        pairing::set_exchange(
            &engine,
            Arc::new(|link, _| Exchanged {
                outcome: Outcome::Paired,
                origin: link.origins[0].clone(),
                token: "session-1".into(),
                descriptor: serde_json::Map::new(),
                expires_at: None,
            }),
        );
        // Before the controllers' own: the pairing action ends here.
        let paired = Rc::new(RefCell::new(Vec::new()));
        {
            let paired = paired.clone();
            Bridge::of(&engine).add_interceptor(
                &engine,
                Rc::new(move |_engine, action, payload| {
                    if action != "pairing.pair" {
                        return false;
                    }
                    let link = payload["link"].as_str().unwrap_or_default();
                    paired.borrow_mut().push(link.to_owned());
                    true
                }),
            );
        }
        let (woken, _wakes) = mpsc::channel();
        let mut streams = Pump::new(move || {
            let _ = woken.send(());
        });
        let wired = hal_c2_shell::streams::wire(&engine, &mut streams);
        let connection = Connection::spawn(&wired.mc);
        let launch = Launch {
            config_dir: Some(home.path().join("config")),
            cache_dir: Some(home.path().join("cache")),
            data_dir: Some(data),
            state_dir: Some(home.path().join("state")),
            ..Launch::default()
        };
        hal_c2_mobile::install(&engine, launch.data_dir.clone(), launch.config_dir.clone());
        hal_c2_shell::start_with(
            &engine,
            &launch,
            connection as Rc<dyn Mc>,
            hal_c2_mobile::registrations(),
        );
        hal_c2_mobile::start(&engine);
        streams.pump(&engine);
        let mut window = TestWindow::new(&engine, 412.0, 915.0);
        let root = hal_c2_shell::runtime::open(&engine).expect("the phone's root");
        window.show(root).expect("the root in the window");
        let mut phone = Phone {
            engine,
            window,
            root,
            streams,
            camera,
            gate,
            paired,
            _home: home,
        };
        phone.app(ApplicationState::Active);
        phone.pump();
        phone
    }

    fn app(&mut self, state: ApplicationState) {
        ljos::testing::set_application_state(&self.engine, state);
        self.pump();
    }

    fn dispatch(&mut self, action: &str) {
        Bridge::of(&self.engine).dispatch(&self.engine, action, json!(null));
        self.pump();
    }

    fn pump(&mut self) {
        let _ = self.root;
        for _ in 0..32 {
            let drained = self.streams.pump(&self.engine);
            let _ = self.window.settle();
            if drained == 0 {
                break;
            }
        }
    }

    /// What a camera that did not start has to say is heard.
    fn settle(&mut self) {
        self.pump();
        while self.camera.deliver(&self.engine) {
            self.pump();
        }
    }

    /// Settles until `condition` holds. Each round's `advance` waits
    /// for every answer promised (a frame read on a compute thread
    /// among them), so a round ends on an event, not a slice of wall
    /// time.
    ///
    /// Never while the gate is held: that wait would sit out the held
    /// reading (`Platform::finish` gives up after 10 s without an
    /// answer, twice an advance) with its compute thread parked, and
    /// another test's reading queued behind it could miss its own
    /// wait. [`Phone::taken`] waits on the gate instead.
    fn wait_for(&mut self, condition: impl Fn(&Phone) -> bool) {
        const ROUNDS: usize = 64;
        assert!(!self.gate.is_held(), "wait_for while a reading is held");
        for _ in 0..ROUNDS {
            self.settle();
            if condition(self) {
                return;
            }
            let _ = self.window.advance(16);
        }
        assert!(condition(self), "wait_for: not so after {ROUNDS} rounds");
    }

    /// How many frames the scanner is done with, read or dropped.
    fn frames_done(&self) -> u64 {
        hal_c2_shell::controller::with::<Scanner, _>(&self.engine, |c, _| c.frames_done())
            .expect("the scanner is free")
    }

    /// Holds the reading of the frames shown next ([`Phone::taken`]).
    fn hold(&self) {
        self.gate.hold();
    }

    /// Every frame shown is done with or being read behind the gate:
    /// what happens next happens while it is read. Not held, nothing
    /// waits and [`Phone::drain`] is the receipt.
    fn taken(&mut self) {
        if !self.gate.is_held() {
            return;
        }
        // Showing a frame is synchronous: the scanner drops it then,
        // or spawns its reading (scanner.rs, `frame`).
        let reading = self.camera.delivered.get() - self.frames_done();
        self.gate.until_waiting(reading);
    }

    /// Lets every reading land and waits until the scanner is done
    /// with every frame shown: the receipt for what a frame did, the
    /// stale ones that do nothing included.
    fn drain(&mut self) {
        self.gate.release();
        self.wait_for(|phone| phone.frames_done() == phone.camera.delivered.get());
    }

    fn state(&self) -> Json {
        Bridge::of(&self.engine)
            .published(&self.engine, "scanner")
            .unwrap_or(Json::Null)
    }

    fn open(&self) -> bool {
        self.state()["open"] == json!(true)
    }

    fn failed(&self) -> bool {
        self.state()["failed"] == json!(true)
    }

    fn access(&self) -> String {
        self.state()["access"].as_str().unwrap_or("").to_owned()
    }

    fn message(&self) -> String {
        self.state()["message"].as_str().unwrap_or("").to_owned()
    }

    fn paired(&self) -> Vec<String> {
        self.paired.borrow().clone()
    }

    fn show(&mut self, frame: Frame) {
        self.camera.show(&self.engine, frame);
    }

    /// The scanner open on a granted camera.
    fn scanning(name: &str) -> Phone {
        let mut phone = Phone::start(name);
        phone.camera.held.set(Access::Granted);
        phone.dispatch("scanner.open");
        phone
    }
}

fn token_of(link: &str) -> String {
    link.split("token=").nth(1).unwrap_or_default().to_owned()
}

// --- tst_Scanner ---------------------------------------------------

/// "A code that is not a pairing code is rejected": the camera keeps
/// looking, and the right code after it is taken.
#[test]
fn another_code_is_refused_and_the_camera_keeps_looking() {
    for code in [
        MENU,
        "WIFI:T:WPA;S:cafe;P:espresso;;",
        "devbox.tailnet.ts.net/pair#token=abc",
        "hal-c2://pair?pairingUrl=javascript%3Aalert(1)%23token%3Dabc",
    ] {
        let mut phone = Phone::scanning("scanner-refuses");
        phone.show(frame_of(&[code]));
        phone.wait_for(|phone| !phone.message().is_empty());
        assert!(
            phone.message().starts_with(NOT_A_PAIRING_CODE),
            "{code}: {}",
            phone.message()
        );
        assert!(phone.paired().is_empty(), "{code} paired");
        assert!(phone.open(), "{code} closed the scanner");
        assert!(phone.camera.in_use.get(), "{code} stopped the camera");

        phone.show(frame_of(&[LINK]));
        phone.wait_for(|phone| !phone.paired().is_empty());
        assert_eq!(phone.paired(), [LINK.to_owned()], "{code}");
    }
}

/// "Of two codes in one frame, the pairing code is the one taken."
#[test]
fn the_pairing_code_among_others_is_taken() {
    let mut phone = Phone::scanning("scanner-among");
    phone.show(frame_of(&[MENU, LINK]));
    phone.wait_for(|phone| !phone.paired().is_empty());
    assert_eq!(phone.paired(), [LINK.to_owned()]);
    assert!(!phone.open());
    assert!(!phone.camera.in_use.get());
}

/// "The app's link to one" pairs with the link it carries, and the
/// camera is off after.
#[test]
fn the_apps_link_to_a_code_pairs_with_the_link_it_carries() {
    let wrapped = format!(
        "hal-c2://pair?pairingUrl={}",
        LINK.bytes()
            .map(|b| format!("%{b:02X}"))
            .collect::<String>()
    );
    let mut phone = Phone::scanning("scanner-wrapped");
    phone.show(frame_of(&[&wrapped]));
    phone.wait_for(|phone| !phone.paired().is_empty());
    assert_eq!(phone.paired(), [LINK.to_owned()]);
    assert!(!phone.open());
    assert!(!phone.camera.in_use.get());
}

/// "Scanning asks for camera access the first time": the question is
/// put once, the camera waits for the answer and is not asked again.
#[test]
fn opening_asks_for_the_camera_once() {
    let mut phone = Phone::start("scanner-asks-once");
    assert!(!phone.open());
    phone.dispatch("scanner.open");
    assert_eq!(phone.camera.asked.get(), 1);
    assert!(phone.open());
    assert_eq!(phone.access(), "asking");
    assert!(!phone.camera.in_use.get());

    phone.camera.reply(&phone.engine, Access::Granted);
    phone.wait_for(|phone| phone.access() == "granted");
    assert!(phone.camera.in_use.get());

    // Allowed once, it is not asked again.
    phone.dispatch("scanner.close");
    phone.dispatch("scanner.open");
    assert_eq!(phone.camera.asked.get(), 1);
    assert!(phone.camera.in_use.get());
}

/// "Denied camera access explains how to recover": the system's
/// settings open, and coming back from them with it allowed starts
/// the camera.
#[test]
fn denied_access_offers_the_system_settings() {
    let mut phone = Phone::start("scanner-settings");
    phone.camera.held.set(Access::Denied);
    phone.camera.defer.set(false);
    phone.camera.answer.set(Access::Denied);
    phone.dispatch("scanner.open");
    phone.wait_for(|phone| phone.access() == "denied");
    assert!(!phone.camera.in_use.get());
    phone.dispatch("scanner.settings");
    assert_eq!(phone.camera.settings_opened.get(), 1);

    // The user allows it there and comes back.
    phone.app(ApplicationState::Inactive);
    phone.camera.held.set(Access::Granted);
    phone.app(ApplicationState::Active);
    assert_eq!(phone.access(), "granted");
    assert!(phone.camera.in_use.get());
}

/// "The camera never runs with the scanner closed or the app behind
/// another."
#[test]
fn the_camera_runs_only_while_the_scanner_shows_and_the_app_is_in_front() {
    let mut phone = Phone::scanning("scanner-gating");
    assert!(phone.camera.in_use.get());

    phone.app(ApplicationState::Inactive);
    assert!(!phone.camera.in_use.get());
    phone.app(ApplicationState::Active);
    assert!(phone.camera.in_use.get());
    phone.app(ApplicationState::Suspended);
    assert!(!phone.camera.in_use.get());
    phone.app(ApplicationState::Active);
    assert!(phone.camera.in_use.get());

    phone.dispatch("scanner.close");
    assert!(!phone.camera.in_use.get());
    // Coming back to the front does not start a closed scanner's camera.
    phone.app(ApplicationState::Inactive);
    phone.app(ApplicationState::Active);
    assert!(!phone.camera.in_use.get());

    phone.dispatch("scanner.open");
    assert!(phone.camera.in_use.get());
    assert_eq!(phone.camera.attempts.get(), 4);
}

/// "A frame that was being read when the scanner closed pairs with
/// nothing."
#[test]
fn a_frame_read_after_closing_is_dropped() {
    let mut phone = Phone::scanning("scanner-dropped");
    phone.hold();
    phone.show(frame_of(&[LINK]));
    phone.taken();
    phone.dispatch("scanner.close");
    phone.drain();
    assert!(phone.paired().is_empty());
}

/// "A camera says only later that it did not start": the scanner
/// lets go of it and says so, is not tried over and over, and tries
/// again when the user does.
#[test]
fn a_camera_that_does_not_start_says_so() {
    let mut phone = Phone::start("scanner-no-start");
    phone.camera.held.set(Access::Granted);
    phone.camera.fault.set(Some(Failure::Stopped));
    phone.dispatch("scanner.open");
    // The camera has been started, and has yet to say how that went.
    assert!(phone.camera.in_use.get());
    assert!(!phone.failed());
    phone.settle();
    assert!(phone.failed());
    assert_eq!(phone.message(), STOPPED);
    assert!(phone.open());
    assert!(!phone.camera.in_use.get());
    assert_eq!(phone.camera.attempts.get(), 1);
    // Not tried over and over.
    phone.app(ApplicationState::Inactive);
    phone.app(ApplicationState::Active);
    phone.settle();
    assert_eq!(phone.camera.attempts.get(), 1);

    // The user's own try is one, and says the same of a camera that
    // still does not start.
    phone.dispatch("scanner.retry");
    assert_eq!(phone.camera.attempts.get(), 2);
    assert!(!phone.failed());
    assert_eq!(phone.message(), "");
    phone.settle();
    assert!(phone.failed());
    assert_eq!(phone.message(), STOPPED);
    assert!(!phone.camera.in_use.get());

    // The other app lets go of it: the next try scans.
    phone.camera.fault.set(None);
    phone.dispatch("scanner.retry");
    phone.settle();
    assert!(phone.camera.in_use.get());
    assert!(!phone.failed());
    assert_eq!(phone.message(), "");
    phone.show(frame_of(&[LINK]));
    phone.wait_for(|phone| !phone.paired().is_empty());
    assert_eq!(phone.paired(), [LINK.to_owned()]);
}

/// "Leaving the scanner and opening it again is a try as well."
#[test]
fn reopening_tries_a_camera_that_failed_again() {
    let mut phone = Phone::scanning("scanner-reopen");
    phone.camera.fault.set(Some(Failure::Stopped));
    phone.dispatch("scanner.close");
    phone.dispatch("scanner.open");
    phone.wait_for(|phone| phone.failed());
    phone.dispatch("scanner.close");
    assert!(!phone.failed());
    assert_eq!(phone.message(), "");
    // Nothing to try again with the scanner closed.
    let attempts = phone.camera.attempts.get();
    phone.dispatch("scanner.retry");
    assert_eq!(phone.camera.attempts.get(), attempts);

    phone.camera.fault.set(None);
    phone.dispatch("scanner.open");
    phone.settle();
    assert!(phone.camera.in_use.get());
    assert!(!phone.failed());
}

/// "A camera that stops while it scans is let go of and said to have
/// stopped", with the frame it was reading pairing with nothing.
#[test]
fn a_camera_that_stops_while_scanning_says_so() {
    let mut phone = Phone::scanning("scanner-stops");
    assert!(phone.camera.in_use.get());
    // A frame of a pairing code is being read as it stops.
    phone.hold();
    phone.show(frame_of(&[LINK]));
    phone.taken();
    phone.camera.fail(&phone.engine, Failure::Stopped);
    phone.pump();
    assert!(phone.failed());
    assert_eq!(phone.message(), STOPPED);
    assert!(phone.open());
    assert!(!phone.camera.in_use.get());
    // The user is reading why the camera stopped.
    phone.drain();
    assert!(phone.paired().is_empty());
    assert!(phone.failed());

    phone.dispatch("scanner.retry");
    assert!(phone.camera.in_use.get());
    assert!(!phone.failed());
    assert_eq!(phone.message(), "");
    assert_eq!(phone.camera.attempts.get(), 2);
}

/// "A failure on its way when the scanner closed is not said of the
/// next camera."
#[test]
fn a_failure_from_before_closing_is_dropped() {
    let mut phone = Phone::start("scanner-late-failure");
    phone.camera.held.set(Access::Granted);
    phone.camera.fault.set(Some(Failure::Stopped));
    phone.dispatch("scanner.open");
    phone.dispatch("scanner.close");
    phone.camera.fault.set(None);
    phone.dispatch("scanner.open");
    assert!(phone.camera.in_use.get());
    phone.settle();
    assert!(!phone.failed());
    assert!(phone.camera.in_use.get());
}

/// "A device with no camera says that, and not that one failed."
#[test]
fn a_device_with_no_camera_says_so() {
    let mut phone = Phone::start("scanner-none");
    phone.camera.held.set(Access::Granted);
    phone.camera.fault.set(Some(Failure::NoCamera));
    phone.dispatch("scanner.open");
    phone.wait_for(|phone| phone.failed());
    assert_eq!(phone.message(), NO_CAMERA);
    assert!(!phone.camera.in_use.get());
    assert_eq!(phone.camera.attempts.get(), 1);
}

// --- tst_ScannerRegression -----------------------------------------

/// Shrunk: Open, Preview, Answer(granted), Frames(pairing code x1,
/// backgrounded meanwhile).
#[test]
fn a_frame_read_across_the_app_going_behind_pairs_with_nothing() {
    let mut phone = Phone::scanning("scanner-regress-behind");
    phone.hold();
    phone.show(frame_of(&[LINK]));
    phone.taken();
    phone.app(ApplicationState::Inactive);
    phone.app(ApplicationState::Active);
    assert!(phone.camera.in_use.get());
    phone.drain();
    assert!(phone.paired().is_empty());
    assert!(phone.open());
}

#[test]
fn a_frame_read_across_the_scanner_reopening_pairs_with_nothing() {
    let mut phone = Phone::scanning("scanner-regress-reopen");
    // Read across the reopening, so it lands on the run check, not
    // on a stopped scanner.
    phone.hold();
    phone.show(frame_of(&[LINK]));
    phone.taken();
    phone.dispatch("scanner.close");
    phone.dispatch("scanner.open");
    assert!(phone.camera.in_use.get());
    phone.drain();
    assert!(phone.paired().is_empty());
    assert!(phone.open());
}

#[test]
fn a_frame_read_across_a_camera_failure_and_retry_pairs_with_nothing() {
    let mut phone = Phone::scanning("scanner-regress-failure");
    phone.hold();
    phone.show(frame_of(&[LINK]));
    phone.taken();
    phone.camera.fail(&phone.engine, Failure::Stopped);
    phone.dispatch("scanner.retry");
    assert!(phone.camera.in_use.get());
    phone.drain();
    assert!(phone.paired().is_empty());
    assert!(phone.open());
}

/// What the camera shows once it runs again is paired with.
#[test]
fn a_frame_from_the_new_run_still_pairs() {
    let mut phone = Phone::scanning("scanner-regress-new-run");
    phone.hold();
    phone.show(frame_of(&[LINK]));
    phone.taken();
    phone.dispatch("scanner.close");
    phone.dispatch("scanner.open");
    phone.drain();
    assert!(phone.paired().is_empty());
    phone.show(frame_of(&[OTHER_LINK]));
    phone.wait_for(|phone| !phone.paired().is_empty());
    phone.drain();
    assert_eq!(phone.paired(), [OTHER_LINK.to_owned()]);
    assert!(!phone.open());
}

// --- tst_ScannerProp -----------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Said {
    Nothing,
    NotAPairingCode,
    NoCamera,
    Stopped,
}

/// What a frame shows.
#[derive(Clone, Copy, Debug)]
enum Shows {
    PairingCode,
    OtherCode,
    Nothing,
}

/// What happens to the camera while a frame is read: nothing, the
/// scanner is closed and opened again, the app goes behind another
/// and comes back, the camera stops by itself and the user tries
/// again.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Meanwhile {
    Nothing,
    Reopened,
    Backgrounded,
    Failed,
}

#[derive(Clone, Debug)]
struct Model {
    open: bool,
    /// The scanner's own word on the camera, and what the system holds.
    access: Access,
    held: Access,
    /// The system's question is on screen.
    asking: bool,
    active: bool,
    failed: bool,
    said: Said,
    fault: Option<Failure>,
    /// The camera is started and not stopped, and how often it was.
    on: bool,
    attempts: usize,
    paired: usize,
    settings_opened: usize,
}

impl Model {
    fn new() -> Model {
        Model {
            open: false,
            access: Access::Undetermined,
            held: Access::Undetermined,
            asking: false,
            active: true,
            failed: false,
            said: Said::Nothing,
            fault: None,
            on: false,
            attempts: 0,
            paired: 0,
            settings_opened: 0,
        }
    }

    /// Starts or stops the camera for what holds now (Scanner::update),
    /// and lets a camera that does not start say so.
    fn update(&mut self) {
        let wanted = self.open && !self.failed && self.access == Access::Granted && self.active;
        if !wanted {
            self.on = false;
        } else if !self.on {
            self.attempts += 1;
            self.on = self.fault.is_none();
            if let Some(fault) = self.fault {
                self.failed = true;
                self.said = if fault == Failure::NoCamera {
                    Said::NoCamera
                } else {
                    Said::Stopped
                };
            }
        }
    }

    fn do_open(&mut self) {
        if self.open {
            return;
        }
        self.open = true;
        self.access = self.held;
        if self.access != Access::Granted {
            self.asking = true;
        }
        self.update();
    }

    fn do_close(&mut self) {
        if !self.open {
            return;
        }
        self.open = false;
        self.failed = false;
        self.said = Said::Nothing;
        self.update();
    }

    fn come_to_front(&mut self, active: bool) {
        if self.active == active {
            return;
        }
        self.active = active;
        if active && self.open && !self.asking {
            self.access = self.held;
        }
        self.update();
    }

    fn stop(&mut self) {
        self.on = false;
        self.failed = true;
        self.said = Said::Stopped;
    }

    fn retry(&mut self) {
        if !self.open || !self.failed {
            return;
        }
        self.failed = false;
        self.said = Said::Nothing;
        self.update();
    }
}

#[derive(Clone, Debug)]
enum Step {
    Open,
    Close,
    Retry,
    Settings,
    /// The user answers the system's question.
    Answer(bool),
    /// The user changes the app's camera access in the system's settings.
    Allow(Access),
    Front(bool),
    /// The screen says it is there: nothing changes.
    Preview,
    /// Whether the next start of the camera works.
    Fault(Option<Failure>),
    /// The running camera stops by itself.
    Stop,
    /// The running camera delivers frames of one picture, one after
    /// another, and something may happen to it before they are read.
    Frames(Shows, usize, Meanwhile),
    /// A frame reaches the scanner while the camera is not running:
    /// one the camera had on its way as it stopped.
    LateFrame(Shows),
}

fn access() -> impl Strategy<Value = Access> {
    prop_oneof![
        Just(Access::Granted),
        Just(Access::Denied),
        Just(Access::Undetermined),
    ]
}

fn shows() -> impl Strategy<Value = Shows> {
    prop_oneof![
        Just(Shows::PairingCode),
        Just(Shows::OtherCode),
        Just(Shows::Nothing),
    ]
}

fn step() -> impl Strategy<Value = Step> {
    prop_oneof![
        2 => Just(Step::Open),
        1 => Just(Step::Close),
        1 => Just(Step::Retry),
        1 => Just(Step::Settings),
        1 => any::<bool>().prop_map(Step::Answer),
        1 => access().prop_map(Step::Allow),
        1 => any::<bool>().prop_map(Step::Front),
        1 => Just(Step::Preview),
        1 => prop_oneof![
            2 => Just(None),
            1 => Just(Some(Failure::Stopped)),
            1 => Just(Some(Failure::NoCamera)),
        ].prop_map(Step::Fault),
        1 => Just(Step::Stop),
        3 => (
            shows(),
            1usize..4,
            prop_oneof![
                2 => Just(Meanwhile::Nothing),
                1 => Just(Meanwhile::Reopened),
                1 => Just(Meanwhile::Backgrounded),
                1 => Just(Meanwhile::Failed),
            ],
        ).prop_map(|(shows, count, meanwhile)| Step::Frames(shows, count, meanwhile)),
        1 => prop_oneof![Just(Shows::PairingCode), Just(Shows::OtherCode)]
            .prop_map(Step::LateFrame),
    ]
}

fn picture(shows: Shows) -> Frame {
    match shows {
        Shows::PairingCode => frame_of(&[LINK]),
        Shows::OtherCode => frame_of(&[MENU]),
        Shows::Nothing => desk(),
    }
}

/// Whether `step` can be taken in `model` (the C++ preconditions);
/// one that cannot is left out of the run.
fn can(step: &Step, model: &Model) -> bool {
    match step {
        Step::Answer(_) => model.asking,
        Step::Stop | Step::Frames(..) => model.on,
        Step::LateFrame(_) => !model.on,
        _ => true,
    }
}

fn apply(step: &Step, m: &mut Model) {
    match step {
        Step::Open => m.do_open(),
        Step::Close => m.do_close(),
        Step::Retry => m.retry(),
        Step::Settings => m.settings_opened += 1,
        Step::Answer(grant) => {
            let given = if *grant {
                Access::Granted
            } else {
                Access::Denied
            };
            m.held = given;
            m.asking = false;
            m.access = given;
            m.update();
        }
        Step::Allow(held) => m.held = *held,
        Step::Front(active) => m.come_to_front(*active),
        Step::Preview => {}
        Step::Fault(fault) => m.fault = *fault,
        Step::Stop => m.stop(),
        Step::Frames(shows, _, meanwhile) => match meanwhile {
            Meanwhile::Nothing => match shows {
                // At most one pairing, after which the scanner is gone.
                Shows::PairingCode => {
                    m.do_close();
                    m.paired += 1;
                }
                Shows::OtherCode => m.said = Said::NotAPairingCode,
                Shows::Nothing => {}
            },
            // What was read pairs with nothing: the camera stopped since.
            Meanwhile::Reopened => {
                m.do_close();
                m.do_open();
            }
            Meanwhile::Backgrounded => {
                m.come_to_front(false);
                m.come_to_front(true);
            }
            Meanwhile::Failed => {
                m.stop();
                m.retry();
            }
        },
        Step::LateFrame(_) => {}
    }
}

fn act(step: &Step, phone: &mut Phone) {
    match step {
        Step::Open => phone.dispatch("scanner.open"),
        Step::Close => phone.dispatch("scanner.close"),
        Step::Retry => phone.dispatch("scanner.retry"),
        Step::Settings => phone.dispatch("scanner.settings"),
        Step::Answer(grant) => {
            let given = if *grant {
                Access::Granted
            } else {
                Access::Denied
            };
            phone.camera.reply(&phone.engine, given);
            phone.pump();
        }
        Step::Allow(held) => phone.camera.held.set(*held),
        Step::Front(active) => {
            // The system tells of a change, not of what holds.
            phone.app(if *active {
                ApplicationState::Active
            } else {
                ApplicationState::Inactive
            });
        }
        Step::Preview => phone.dispatch("scanner.preview"),
        Step::Fault(fault) => phone.camera.fault.set(*fault),
        Step::Stop => {
            phone.camera.fail(&phone.engine, Failure::Stopped);
            phone.pump();
        }
        Step::Frames(shows, count, meanwhile) => {
            // Read across what happens meanwhile, so it lands after it.
            if *meanwhile != Meanwhile::Nothing {
                phone.hold();
            }
            for _ in 0..*count {
                phone.show(picture(*shows));
            }
            phone.taken();
            match meanwhile {
                Meanwhile::Nothing => {}
                Meanwhile::Reopened => {
                    phone.dispatch("scanner.close");
                    phone.dispatch("scanner.open");
                }
                Meanwhile::Backgrounded => {
                    phone.app(ApplicationState::Inactive);
                    phone.app(ApplicationState::Active);
                }
                Meanwhile::Failed => {
                    phone.camera.fail(&phone.engine, Failure::Stopped);
                    phone.dispatch("scanner.retry");
                }
            }
            phone.drain();
        }
        Step::LateFrame(shows) => {
            phone.camera.show_late(&phone.engine, picture(*shows));
            phone.drain();
        }
    }
    phone.settle();
}

fn check(phone: &Phone, m: &Model) -> Result<(), TestCaseError> {
    let state = phone.state();
    prop_assert_eq!(&state["open"], &json!(m.open));
    let access = if m.asking {
        "asking"
    } else {
        match m.access {
            Access::Granted => "granted",
            Access::Denied => "denied",
            Access::Undetermined => "unknown",
        }
    };
    prop_assert_eq!(&state["access"], &json!(access));
    prop_assert_eq!(&state["failed"], &json!(m.failed));
    let message = phone.message();
    match m.said {
        Said::Nothing => prop_assert!(message.is_empty(), "said {message}"),
        Said::NotAPairingCode => prop_assert!(message.starts_with(NOT_A_PAIRING_CODE)),
        Said::NoCamera => prop_assert!(message.starts_with("This device has no camera.")),
        Said::Stopped => {
            prop_assert!(message.starts_with("The camera cannot be used right now."));
        }
    }
    prop_assert_eq!(phone.camera.in_use.get(), m.on, "the camera in use");
    prop_assert_eq!(phone.camera.attempts.get(), m.attempts, "starts");
    prop_assert_eq!(phone.camera.asking(), m.asking, "the system's question");
    prop_assert_eq!(phone.camera.settings_opened.get(), m.settings_opened);
    let paired = phone.paired();
    prop_assert_eq!(paired.len(), m.paired, "pairings");
    for link in paired {
        prop_assert_eq!(token_of(&link), TOKEN);
    }
    Ok(())
}

proptest! {
    #![proptest_config(proptest::test_runner::Config { cases: 24, ..proptest::test_runner::Config::default() })]

    /// The scanner against a model of its camera: opened and closed,
    /// the user's answer to the camera question and the system's
    /// settings, the app going behind another and back, a camera that
    /// does not start or stops by itself, and frames (a pairing code,
    /// another code or none, several at once, one read across a stop
    /// of the camera, one landing after it). A pairing code is paired
    /// with once, and nothing read off a camera that has stopped
    /// since is.
    #[test]
    fn the_scanner_agrees_with_the_model_of_its_camera(
        steps in prop::collection::vec(step(), 0..24),
    ) {
        let mut phone = Phone::start("scanner-parity-prop");
        let mut model = Model::new();
        for step in steps {
            if !can(&step, &model) {
                continue;
            }
            apply(&step, &mut model);
            act(&step, &mut phone);
            check(&phone, &model)?;
        }
    }
}
