//! The desktop updater as a state machine (tst_DesktopUpdaterProp.cpp,
//! hal-c2#2072): checks the user starts and the timer starts (15 s after
//! launch, then every 4 minutes), each answered later with an error, nothing
//! newer or a release; downloads that finish or fail; installs that relaunch
//! or fail; and track switches tried along the way. After every step the
//! updater runs at most one step, offers and keeps what the model says (a
//! downloaded update survives a check that fails or finds nothing), refuses
//! what it must, has its MC running unless an install is under way or done,
//! and quits only after an install succeeded. (The release-notes laws are
//! in tests/parity_s1a_prop.rs.)

use std::cell::{Cell, RefCell};
use std::collections::HashSet;
use std::rc::Rc;

use hal_c2_shell::controllers::desktop_update::{
    Backend, Clock, Event, POLL_INTERVAL_MS, Platform, STARTUP_DELAY_MS, deliver, set_platform,
};
use hal_c2_shell::desktop_update::{Environment, Release};
use ljos::prelude::Engine;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::page::toasts;

const CURRENT: &str = "1.3.0";
const RELEASES: [&str; 6] = [
    "",
    "1.2.0",
    "1.3.0",
    "1.4.0",
    "1.5.0",
    "1.6.0-nightly.20260901.1",
];

struct Timer {
    due: i64,
    order: u64,
    run: Rc<dyn Fn(&Engine)>,
}

#[derive(Default)]
struct ClockInner {
    now: i64,
    next: u64,
    timers: Vec<Timer>,
}

#[derive(Clone, Default)]
struct FakeClock(Rc<RefCell<ClockInner>>);

impl FakeClock {
    fn advance(&self, engine: &Engine, ms: i64) {
        let end = self.0.borrow().now + ms;
        loop {
            let timer = {
                let mut inner = self.0.borrow_mut();
                let due = inner
                    .timers
                    .iter()
                    .enumerate()
                    .min_by_key(|(_, t)| (t.due, t.order))
                    .map(|(i, _)| i);
                match due {
                    Some(i) if inner.timers[i].due <= end => {
                        let timer = inner.timers.remove(i);
                        inner.now = inner.now.max(timer.due);
                        timer
                    }
                    _ => break,
                }
            };
            (timer.run)(engine);
        }
        self.0.borrow_mut().now = end;
    }
}

impl Clock for FakeClock {
    fn now_ms(&self) -> i64 {
        1_790_000_000_000 + self.0.borrow().now
    }
    fn after(&self, _engine: &Engine, ms: i64, run: Rc<dyn Fn(&Engine)>) {
        let mut inner = self.0.borrow_mut();
        let (due, order) = (inner.now + ms, inner.next);
        inner.next += 1;
        inner.timers.push(Timer { due, order, run });
    }
}

/// Every step waits for the property to answer it.
#[derive(Default)]
struct Held {
    fetching: bool,
    downloading: String,
    download_held: bool,
    install_held: bool,
    staged: HashSet<String>,
    events: Vec<Event>,
}

struct FakeBackend(Rc<RefCell<Held>>);

impl Backend for FakeBackend {
    fn fetch(&mut self, _environment: &Environment) -> Vec<Event> {
        self.0.borrow_mut().fetching = true;
        Vec::new()
    }
    fn download(&mut self, release: &Release) -> Vec<Event> {
        let mut held = self.0.borrow_mut();
        held.downloading = release.version.clone();
        held.download_held = true;
        Vec::new()
    }
    fn staged(&self, version: &str) -> bool {
        self.0.borrow().staged.contains(version)
    }
    fn install(&mut self, _environment: &Environment, _version: &str) -> Vec<Event> {
        self.0.borrow_mut().install_held = true;
        Vec::new()
    }
    fn arrive(&mut self) -> Vec<Event> {
        std::mem::take(&mut self.0.borrow_mut().events)
    }
}

#[derive(Clone, Debug)]
enum Op {
    Check,
    AnswerCheck(usize, bool),
    Download,
    AnswerDownload(bool),
    Install,
    AnswerInstall(bool),
    Advance(usize),
    SwitchTrack,
}

const ADVANCES: [i64; 3] = [1_000, STARTUP_DELAY_MS, POLL_INTERVAL_MS];

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => Just(Op::Check),
        3 => (0..RELEASES.len(), any::<bool>()).prop_map(|(v, f)| Op::AnswerCheck(v, f)),
        2 => Just(Op::Download),
        2 => any::<bool>().prop_map(Op::AnswerDownload),
        2 => Just(Op::Install),
        1 => any::<bool>().prop_map(Op::AnswerInstall),
        1 => (0..ADVANCES.len()).prop_map(Op::Advance),
        1 => Just(Op::SwitchTrack),
    ]
}

#[derive(Clone, Default)]
struct Model {
    /// "", check, download or install: what is waiting for its answer.
    active: &'static str,
    status: &'static str,
    offered: String,
    downloaded: String,
    quit: bool,
    elapsed: i64,
    next_poll: i64,
}

impl Model {
    fn can_check(&self) -> bool {
        !self.quit && self.active.is_empty() && self.status != "downloading"
    }
    fn can_download(&self) -> bool {
        !self.quit && self.active.is_empty() && self.status == "available"
    }
    fn can_install(&self) -> bool {
        !self.quit
            && self.active.is_empty()
            && !self.downloaded.is_empty()
            && self.status == "downloaded"
    }
    fn start_check(&mut self) {
        self.active = "check";
        self.status = "checking";
    }
}

fn newer(version: &str) -> bool {
    !version.is_empty()
        && !version.contains('-')
        && hal_c2_shell::desktop_update::compare_versions(version, CURRENT) > 0
}

fn release(version: &str) -> Release {
    Release {
        version: version.to_owned(),
        prerelease: version.contains('-'),
        asset: format!("https://updates.example/HAL-C2-{version}.AppImage"),
        file: format!("HAL-C2-{version}.AppImage"),
        ..Release::default()
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 48, ..ProptestConfig::default() })]

    #[test]
    fn the_updater_runs_one_step_at_a_time_and_keeps_what_it_downloaded(
        ops in proptest::collection::vec(op(), 1..40)
    ) {
        let held = Rc::new(RefCell::new(Held::default()));
        let clock = FakeClock::default();
        let (stops, starts, quit) = (Rc::new(Cell::new(0)), Rc::new(Cell::new(0)), Rc::new(Cell::new(0)));
        let stored = Rc::new(Cell::new(0));
        set_platform(Platform {
            environment: Some(Environment {
                app_version: CURRENT.into(),
                platform: "linux".into(),
                app_image: "/opt/hal-c2/HAL-C2.AppImage".into(),
                packaged: true,
                feed_url: "https://updates.example/releases".into(),
                host_arch: "x64".into(),
                app_arch: "x64".into(),
                ..Environment::default()
            }),
            backend: Some(Rc::new(RefCell::new(FakeBackend(held.clone())))),
            clock: Some(Rc::new(clock.clone())),
            stop_mc: Some({ let n = stops.clone(); Rc::new(move || n.set(n.get() + 1)) }),
            start_mc: Some({ let n = starts.clone(); Rc::new(move || n.set(n.get() + 1)) }),
            quit: Some({ let n = quit.clone(); Rc::new(move || n.set(n.get() + 1)) }),
            open_url: None,
            persist_track: Some({
                let n = stored.clone();
                Rc::new(move |_| {
                    n.set(n.get() + 1);
                    Some("Read-only settings.".to_owned())
                })
            }),
        });
        // No MC to wait for: the controllers are active at once.
        let home = crate::workspace::scratch("desktop-updater-parity");
        let hub = Hub::with(hal_c2_shell::Launch {
            config_dir: Some(home.join("config")),
            data_dir: Some(home.join("data")),
            ..hal_c2_shell::Launch::default()
        });
        prop_assert!(!hub.published("desktopUpdate").is_null());
        let mut model = Model { status: "idle", next_poll: STARTUP_DELAY_MS, ..Model::default() };

        for op in ops {
            let mut persisted = stored.get();
            let mut refused = None;
            match op {
                Op::Check => {
                    if model.can_check() {
                        model.start_check();
                    }
                    hub.dispatch("desktopUpdate.check", json!({}));
                }
                Op::AnswerCheck(version, fails) => {
                    if model.active != "check" {
                        continue;
                    }
                    let version = RELEASES[version];
                    model.active = "";
                    if !fails && newer(version) {
                        model.offered = version.to_owned();
                        if model.downloaded != version {
                            model.downloaded.clear();
                        }
                        model.status = if model.downloaded.is_empty() { "available" } else { "downloaded" };
                    } else if !model.downloaded.is_empty() {
                        model.status = "downloaded";
                        if !fails {
                            model.offered = model.downloaded.clone();
                        }
                    } else if fails {
                        model.status = "error";
                    } else {
                        model.status = "up-to-date";
                        model.offered.clear();
                    }
                    prop_assert!(std::mem::take(&mut held.borrow_mut().fetching));
                    let answer = if fails {
                        Err("Network unreachable".to_owned())
                    } else if version.is_empty() {
                        Ok(vec![])
                    } else {
                        Ok(vec![release(version)])
                    };
                    held.borrow_mut().events.push(Event::Fetched(answer));
                    deliver(&hub.engine);
                }
                Op::Download => {
                    let started = model.can_download();
                    if started {
                        model.active = "download";
                        model.status = "downloading";
                    }
                    hub.dispatch("desktopUpdate.download", json!({}));
                    if started {
                        prop_assert_eq!(&held.borrow().downloading, &model.offered);
                    }
                }
                Op::AnswerDownload(fails) => {
                    if model.active != "download" {
                        continue;
                    }
                    model.active = "";
                    if fails {
                        model.status = "available";
                    } else {
                        model.downloaded = model.offered.clone();
                        model.status = "downloaded";
                    }
                    let mut h = held.borrow_mut();
                    prop_assert!(std::mem::take(&mut h.download_held));
                    if fails {
                        h.events.push(Event::Downloaded(Some("Disk full".into())));
                    } else {
                        let version = h.downloading.clone();
                        h.staged.insert(version);
                        h.events.push(Event::Downloaded(None));
                    }
                    drop(h);
                    deliver(&hub.engine);
                }
                Op::Install => {
                    if model.can_install() {
                        model.active = "install";
                    }
                    hub.dispatch("desktopUpdate.install", json!({}));
                    let question = hub.published("confirmation");
                    if question.is_object() {
                        hub.dispatch(
                            "confirmation.answer",
                            json!({"requestId": question["requestId"], "accepted": true}),
                        );
                    }
                }
                Op::AnswerInstall(fails) => {
                    if model.active != "install" || model.quit {
                        continue;
                    }
                    if fails {
                        model.active = "";
                        model.status = "downloaded";
                    } else {
                        model.quit = true;
                    }
                    let mut h = held.borrow_mut();
                    prop_assert!(std::mem::take(&mut h.install_held));
                    h.events.push(Event::Installed(fails.then(|| "Could not replace it.".to_owned())));
                    drop(h);
                    deliver(&hub.engine);
                }
                Op::Advance(by) => {
                    model.elapsed += ADVANCES[by];
                    while model.next_poll <= model.elapsed {
                        if model.can_check() {
                            model.start_check();
                        }
                        model.next_poll += POLL_INTERVAL_MS;
                    }
                    clock.advance(&hub.engine, ADVANCES[by]);
                }
                Op::SwitchTrack => {
                    refused = Some(if model.active.is_empty() {
                        "Read-only settings.".to_owned()
                    } else {
                        format!(
                            "The update track cannot change while an update {} is in progress.",
                            model.active
                        )
                    });
                    hub.dispatch("desktopUpdate.setTrack", json!({"channel": "nightly"}));
                    persisted += i32::from(model.active.is_empty());
                }
            }
            // What the updater shows is the model's.
            let view = hub.published("desktopUpdate");
            let state = &view["state"];
            prop_assert_eq!(state["status"].as_str(), Some(model.status));
            let name = |v: &str| (!v.is_empty()).then(|| v.to_owned());
            prop_assert_eq!(state["availableVersion"].as_str().map(str::to_owned), name(&model.offered));
            prop_assert_eq!(state["downloadedVersion"].as_str().map(str::to_owned), name(&model.downloaded));
            prop_assert_eq!(quit.get(), i32::from(model.quit));
            // The MC is down only while an install runs and after it succeeded.
            let down = model.active == "install" || model.quit;
            prop_assert_eq!(stops.get() - starts.get(), i32::from(down));
            prop_assert_eq!(stored.get(), persisted);
            prop_assert_eq!(view["canChangeTrack"].as_bool(), Some(model.active.is_empty()));
            if let Some(reason) = refused {
                // Either way nothing changes but what the user is told.
                prop_assert_eq!(state["channel"].as_str(), Some(hal_c2_shell::desktop_update::STABLE));
                prop_assert!(
                    toasts(&hub).iter().any(|(title, said)| title == "Could not change update track" && *said == reason),
                    "no toast told {reason}: {:?}", toasts(&hub)
                );
            }
        }
    }
}
