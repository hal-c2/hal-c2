//! A server's update requests as a state machine (hal-c2#2519, #2626):
//! requests, cancels, checks the user and the timer start, each answered
//! later with nothing newer, an error or an update, downloads the request
//! or the user starts, each making progress and then failing or landing,
//! and time passing. A request looks again before it says the app is
//! current, answers with the check's result, downloads what is offered (up
//! to three times) and prepares it. It waits at most `CHECK_RESULT_WAIT_MS`
//! for a check under way (its own or one that was running when it came)
//! and at most `DOWNLOAD_STALL_MS` past a download's last progress (or its
//! own start, when later) before it fails with the desktop's reason, so
//! the MC hears it before its own deadline. A slow download that keeps
//! moving is waited for, and what a download reports after its request
//! gave up is not that request's.

use std::cell::RefCell;
use std::rc::Rc;

use hal_c2_shell::controllers::desktop_update::{
    Backend, CHECK_RESULT_WAIT_MS, Clock, DOWNLOAD_STALL_MS, Event, POLL_INTERVAL_MS, Platform,
    STARTUP_DELAY_MS, deliver, set_platform,
};
use hal_c2_shell::desktop_update::{DOWNLOAD_STALLED, Environment, NO_CHECK_RESULT, Release};
use ljos::prelude::Engine;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;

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

/// Every check and download waits for the property to answer it.
#[derive(Default)]
struct Held {
    fetches: i32,
    fetching: bool,
    downloads: i32,
    downloading: bool,
    staged: bool,
    events: Vec<Event>,
}

struct FakeBackend(Rc<RefCell<Held>>);

impl Backend for FakeBackend {
    fn fetch(&mut self, _environment: &Environment) -> Vec<Event> {
        let mut held = self.0.borrow_mut();
        held.fetches += 1;
        held.fetching = true;
        Vec::new()
    }
    fn download(&mut self, _release: &Release) -> Vec<Event> {
        let mut held = self.0.borrow_mut();
        held.downloads += 1;
        held.downloading = true;
        Vec::new()
    }
    fn staged(&self, _version: &str) -> bool {
        self.0.borrow().staged
    }
    fn install(&mut self, _environment: &Environment, _version: &str) -> Vec<Event> {
        unreachable!("nothing is downloaded")
    }
    fn arrive(&mut self) -> Vec<Event> {
        std::mem::take(&mut self.0.borrow_mut().events)
    }
}

#[derive(Clone, Copy, Debug)]
enum Answer {
    Nothing,
    Error,
    Offer,
}

#[derive(Clone, Debug)]
enum Op {
    Request,
    Cancel,
    Check,
    Answer(Answer),
    /// The user downloads what is offered.
    Download,
    Progress,
    /// The download lands, or fails (true).
    Finish(bool),
    Advance(usize),
}

const ADVANCES: [i64; 6] = [
    1,
    30_000,
    CHECK_RESULT_WAIT_MS - 1,
    CHECK_RESULT_WAIT_MS,
    DOWNLOAD_STALL_MS - 1,
    DOWNLOAD_STALL_MS,
];
const ERROR: &str = "Network unreachable";
const DOWNLOAD_ERROR: &str = "Connection reset";
const MAX_REMOTE_DOWNLOADS: i32 = 3;

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => Just(Op::Request),
        1 => Just(Op::Cancel),
        1 => Just(Op::Check),
        3 => prop_oneof![Just(Answer::Nothing), Just(Answer::Error), Just(Answer::Offer)]
            .prop_map(Op::Answer),
        1 => Just(Op::Download),
        3 => Just(Op::Progress),
        2 => any::<bool>().prop_map(Op::Finish),
        3 => (0..ADVANCES.len()).prop_map(Op::Advance),
    ]
}

struct Run {
    id: String,
    started_at: i64,
    checks: i32,
    downloads: i32,
    /// The check this run's limit is set for, and when it passes.
    limit: Option<(i32, i64)>,
}

#[derive(Default)]
struct Model {
    now: i64,
    next_poll: i64,
    /// idle, checking, up-to-date, error, available, downloading or
    /// downloaded.
    status: &'static str,
    /// The check under way, by its number.
    checking: Option<i32>,
    checks: i32,
    downloading: bool,
    downloads: i32,
    /// When the download under way started or last made progress.
    progress_at: i64,
    /// A download landed: every later check keeps it.
    downloaded: bool,
    run: Option<Run>,
    requests: i32,
    /// What each request ended with: id, outcome, reason.
    outcomes: Vec<(String, String, String)>,
}

impl Model {
    fn start_check(&mut self) -> bool {
        if self.checking.is_some() || self.downloading {
            return false;
        }
        self.checks += 1;
        self.checking = Some(self.checks);
        self.status = "checking";
        true
    }

    fn start_download(&mut self) {
        self.downloads += 1;
        self.downloading = true;
        self.progress_at = self.now;
        self.status = "downloading";
    }

    /// When the run waiting on the download under way gives up on it.
    fn stall_due(&self) -> Option<i64> {
        let run = self.run.as_ref().filter(|_| self.downloading)?;
        Some(run.started_at.max(self.progress_at) + DOWNLOAD_STALL_MS)
    }

    fn finish(&mut self, outcome: &str, reason: &str) {
        if let Some(run) = self.run.take() {
            self.outcomes
                .push((run.id, outcome.to_owned(), reason.to_owned()));
        }
    }

    /// What the run does next, with the state as it now stands.
    fn step(&mut self) {
        let Some(run) = &mut self.run else { return };
        match self.status {
            "checking" | "downloading" => {}
            "downloaded" => return self.finish("ready-to-install", ""),
            "available" if run.downloads >= MAX_REMOTE_DOWNLOADS => {
                return self.finish("failed", DOWNLOAD_ERROR);
            }
            "available" => {
                run.downloads += 1;
                self.start_download();
            }
            "up-to-date" if run.checks > 0 => return self.finish("up-to-date", ""),
            "error" if run.checks > 0 => return self.finish("failed", ERROR),
            _ => {
                run.checks += 1;
                self.start_check();
            }
        }
        let (now, checking) = (self.now, self.checking);
        let run = self.run.as_mut().expect("a run still waiting");
        if let Some(check) = checking
            && run.limit.is_none_or(|(limited, _)| limited != check)
        {
            run.limit = Some((check, now + CHECK_RESULT_WAIT_MS));
        }
    }

    fn advance(&mut self, ms: i64) {
        let end = self.now + ms;
        loop {
            let limit = self
                .run
                .as_ref()
                .and_then(|run| run.limit)
                .filter(|(check, _)| self.checking == Some(*check))
                .map(|(_, due)| due);
            let stall = self.stall_due();
            let next = [limit, stall]
                .into_iter()
                .flatten()
                .fold(self.next_poll, i64::min);
            if next > end {
                break;
            }
            self.now = next;
            if limit == Some(next) {
                self.finish("failed", NO_CHECK_RESULT);
            } else if stall == Some(next) {
                self.finish("failed", DOWNLOAD_STALLED);
            } else {
                if self.start_check() {
                    self.step();
                }
                self.next_poll += POLL_INTERVAL_MS;
            }
        }
        self.now = end;
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 48, ..ProptestConfig::default() })]

    #[test]
    fn a_request_never_waits_past_its_limits(
        ops in proptest::collection::vec(op(), 1..40)
    ) {
        let held = Rc::new(RefCell::new(Held::default()));
        let clock = FakeClock::default();
        set_platform(Platform {
            environment: Some(Environment {
                app_version: "1.3.0".into(),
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
            ..Platform::default()
        });
        let home = crate::workspace::scratch("desktop-update-requests");
        let hub = Hub::with(hal_c2_shell::Launch {
            config_dir: Some(home.join("config")),
            data_dir: Some(home.join("data")),
            ..hal_c2_shell::Launch::default()
        });
        hub.mc.set_ready(&hub.engine, true);
        let mut model = Model { status: "idle", next_poll: STARTUP_DELAY_MS, ..Model::default() };
        let control = |kind: &str, id: &str| {
            hub.mc.frame(
                &hub.engine,
                "desktopUpdateControl",
                "",
                json!({"t": "desktopUpdateControl",
                       "event": {"version": 1, "type": kind, "requestId": id}}),
            );
        };

        for op in ops {
            match op {
                Op::Request => {
                    model.requests += 1;
                    let id = format!("req-{}", model.requests);
                    model.run = Some(Run {
                        id: id.clone(),
                        started_at: model.now,
                        checks: 0,
                        downloads: 0,
                        limit: None,
                    });
                    model.step();
                    control("requestDesktopUpdate", &id);
                }
                Op::Cancel => {
                    let Some(run) = model.run.take() else { continue };
                    control("cancelDesktopUpdate", &run.id);
                }
                Op::Check => {
                    if model.start_check() {
                        model.step();
                    }
                    hub.dispatch("desktopUpdate.check", json!({}));
                }
                Op::Answer(answer) => {
                    if model.checking.take().is_none() {
                        continue;
                    }
                    model.status = match answer {
                        _ if model.downloaded => "downloaded",
                        Answer::Nothing => "up-to-date",
                        Answer::Error => "error",
                        Answer::Offer => "available",
                    };
                    model.step();
                    let mut h = held.borrow_mut();
                    prop_assert!(std::mem::take(&mut h.fetching));
                    h.events.push(Event::Fetched(match answer {
                        Answer::Nothing => Ok(vec![]),
                        Answer::Error => Err(ERROR.into()),
                        Answer::Offer => Ok(vec![Release {
                            version: "1.4.0".into(),
                            ..Release::default()
                        }]),
                    }));
                    drop(h);
                    deliver(&hub.engine);
                }
                Op::Download => {
                    if model.status == "available" {
                        model.start_download();
                        model.step();
                    }
                    hub.dispatch("desktopUpdate.download", json!({}));
                }
                Op::Progress => {
                    if !model.downloading {
                        continue;
                    }
                    model.progress_at = model.now;
                    held.borrow_mut().events.push(Event::Progress(50));
                    deliver(&hub.engine);
                }
                Op::Finish(fails) => {
                    if !model.downloading {
                        continue;
                    }
                    model.downloading = false;
                    model.downloaded |= !fails;
                    model.status = if fails { "available" } else { "downloaded" };
                    model.step();
                    let mut h = held.borrow_mut();
                    prop_assert!(std::mem::take(&mut h.downloading));
                    h.staged |= !fails;
                    h.events.push(Event::Downloaded(fails.then(|| DOWNLOAD_ERROR.into())));
                    drop(h);
                    deliver(&hub.engine);
                }
                Op::Advance(by) => {
                    model.advance(ADVANCES[by]);
                    clock.advance(&hub.engine, ADVANCES[by]);
                }
            }
            // Every check the model started, and no other.
            prop_assert_eq!(held.borrow().fetches, model.checks);
            prop_assert_eq!(held.borrow().fetching, model.checking.is_some());
            // Every download the model started, and no other.
            prop_assert_eq!(held.borrow().downloads, model.downloads);
            prop_assert_eq!(held.borrow().downloading, model.downloading);
            let view = hub.published("desktopUpdate");
            prop_assert_eq!(view["state"]["status"].as_str(), Some(model.status));
            // What each request ended with, once, in order.
            let heard: Vec<(String, String, String)> = hub
                .mc
                .calls
                .borrow()
                .iter()
                .filter(|(_, method, payload)| {
                    method == "server.reportDesktopUpdateStatus" && !payload["outcome"].is_null()
                })
                .map(|(_, _, payload)| {
                    let text = |v: &serde_json::Value| v.as_str().unwrap_or_default().to_owned();
                    (text(&payload["requestId"]), text(&payload["outcome"]), text(&payload["reason"]))
                })
                .collect();
            prop_assert_eq!(&heard, &model.outcomes);
            // A request still waiting on a check has not waited out its limit.
            if let (Some(run), Some(check)) = (&model.run, model.checking) {
                let (limited, due) = run.limit.expect("a waiting run has a limit");
                prop_assert_eq!(limited, check);
                prop_assert!(model.now < due);
                prop_assert!(due - model.now <= CHECK_RESULT_WAIT_MS);
            }
            // A request still waiting on a download has not gone a whole
            // bound without progress.
            if let Some(due) = model.stall_due() {
                prop_assert!(model.now < due);
            }
        }
    }
}
