//! Alerts as threads change under them: runs started, completed, failed or
//! stopped at the usage limit, approval and input asked for and answered,
//! threads archived and unarchived, and a thread arriving mid-case; the
//! window focused and not, the device's notification mode and in-app alerts
//! changed, the system's permission given and taken back, threads muted
//! (directly or from the palette for the thread shown), threads shown, and
//! the in-app alert's "Open thread" and a system notification clicked. After
//! every step the sounds played, the system notifications on screen, the
//! badge, the toasts, the route, the muted threads (and what this device
//! keeps of them), the mode in effect and the palette's mute command are what
//! the model says. (Ported from mobile-qt's `tst_KeysAlertProp`.)
//!
//! The model follows threads only while some alert is on, and starts afresh
//! when one turns on: what changed while every alert was off stays quiet.
//!
//! The threads go in as the store hands them over (`set_threads`, with the
//! status the sidebar gives them); the store's own derivation is the
//! sidebar's to prove (`sidebar_prop`).

use std::cell::{Cell, RefCell};
use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;
use std::rc::Rc;

use hal_c2_shell::Launch;
use hal_c2_shell::commands::Commands;
use hal_c2_shell::controllers::alerts::{
    AlertController, AlertRun, AlertThread, MUTED_KEY, Presenter, TOGGLE_MUTE, has_sound,
    has_system_notifications,
};
use hal_c2_shell::controllers::navigation::{Navigation, Route};
use hal_c2_shell::controllers::settings::Settings;
use hal_c2_shell::controllers::toasts::Toasts;
use ljos::prelude::{BadgeService, Platform};
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;

const IDS: [&str; 3] = ["t1", "t2", "t3"];
const LATE: &str = "late";
const MODES: [&str; 4] = ["off", "notifications", "sound", "notifications-and-sound"];
const OPEN_THREAD: &str = "Open thread";

fn key_of(id: &str) -> String {
    format!("env-a:{id}")
}

/// A thread's row, as the store has it.
#[derive(Clone, Debug, Default)]
struct Thread {
    title: String,
    runs: u32,
    /// The latest run's: empty before any, running, completed, failed.
    status: String,
    /// What it waits on: approval, input, or nothing.
    pending: String,
    error_class: String,
    /// Minutes after the epoch.
    completed_at: Option<i64>,
    archived: bool,
}

impl Thread {
    fn run_id(&self) -> String {
        format!("run-{}", self.runs)
    }

    /// What the sidebar calls it, then evaluate()'s failed.
    fn shown(&self) -> &'static str {
        if self.pending == "approval" {
            "approval"
        } else if self.pending == "input" {
            "input"
        } else if self.status == "running" {
            "working"
        } else if self.status == "failed" {
            if self.error_class == "usage_limit" {
                "limited"
            } else {
                "failed"
            }
        } else {
            "ready"
        }
    }

    fn alert_thread(&self, id: &str) -> AlertThread {
        AlertThread {
            key: key_of(id),
            title: self.title.clone(),
            subagent: false,
            archived: self.archived,
            // The sidebar's word: a failed run reads as ready until
            // evaluate() looks at the run.
            status: match self.shown() {
                "failed" => "ready".into(),
                other => other.into(),
            },
            latest_run: (self.runs > 0).then(|| AlertRun {
                run_id: self.run_id(),
                status: self.status.clone(),
                completed_at: self.completed_at.map(|minute| minute * 60_000),
            }),
        }
    }
}

#[derive(Clone, Debug, Default)]
struct Seen {
    attention: String,
    completion: Option<i64>,
}

#[derive(Clone, Debug, PartialEq)]
struct Toast {
    kind: String,
    title: String,
    description: String,
    /// The thread "Open thread" shows; empty for any other toast.
    key: String,
}

#[derive(Clone, Debug)]
struct Model {
    threads: BTreeMap<String, Thread>,
    seen: BTreeMap<String, Seen>,
    mode: String,
    in_app: bool,
    focused: bool,
    allowed: bool,
    muted: BTreeSet<String>,
    route: String,
    minute: i64,
    sounds: Vec<String>,
    notifications: BTreeMap<String, (String, String)>,
    badge: Option<u32>,
    unseen: u32,
    toasts: Vec<Toast>,
}

impl Model {
    fn active(&self) -> bool {
        self.mode != "off" || self.in_app
    }

    fn toast(&mut self, toast: Toast) {
        self.toasts.insert(0, toast);
    }

    fn alert(&mut self, id: &str, kind: &str, status: &str) {
        let key = key_of(id);
        let title = if kind == "completion" {
            "Thread completed"
        } else {
            match status {
                "approval" => "Approval needed",
                "limited" => "Usage limit reached",
                "failed" => "Thread failed",
                _ => "Input needed",
            }
        };
        let thread_title = self.threads[id].title.clone();
        if has_sound(&self.mode) {
            self.sounds.push(kind.into());
        }
        if kind == "completion" && !self.focused {
            self.unseen += 1;
            self.badge = Some(self.unseen);
        }
        if self.in_app && self.focused && key != self.route {
            let kind_of_toast = if kind == "completion" {
                "success"
            } else if status == "failed" {
                "error"
            } else {
                "warning"
            };
            self.toast(Toast {
                kind: kind_of_toast.into(),
                title: title.into(),
                description: thread_title,
                key,
            });
            return;
        }
        if !has_system_notifications(&self.mode) || self.focused || !self.allowed {
            return;
        }
        self.notifications.insert(key, (title.into(), thread_title));
    }

    /// What the threads are now against what was followed: a change of a
    /// thread followed before, neither archived nor muted, alerts.
    fn evaluate(&mut self) {
        if !self.active() {
            self.seen.clear();
            return;
        }
        let mut next = BTreeMap::new();
        let ids: Vec<String> = self.threads.keys().cloned().collect();
        for id in ids {
            let thread = self.threads[&id].clone();
            let status = thread.shown();
            let prior = self.seen.get(&id).cloned();
            let mut now = Seen::default();
            if matches!(status, "input" | "approval" | "failed" | "limited") {
                now.attention = format!("{}:{status}", thread.run_id());
            }
            if status == "ready" && thread.status == "completed" && thread.completed_at.is_some() {
                now.completion = thread.completed_at;
            } else if let Some(prior) = &prior {
                now.completion = prior.completion;
            }
            next.insert(id.clone(), now.clone());
            let Some(prior) = prior else { continue };
            if thread.archived || self.muted.contains(&key_of(&id)) {
                continue;
            }
            if !now.attention.is_empty() && now.attention != prior.attention {
                self.alert(&id, "input", status);
            } else if now
                .completion
                .is_some_and(|at| prior.completion.is_none_or(|before| at > before))
            {
                self.alert(&id, "completion", status);
            }
        }
        self.seen = next;
    }

    /// An alert turned on starts from the threads as they are; all off
    /// forgets them.
    fn settle(&mut self) {
        if !self.active() || self.seen.is_empty() {
            self.evaluate();
        }
    }

    fn change(&mut self, id: &str, edit: impl FnOnce(&mut Thread, i64)) {
        self.minute += 1;
        let minute = self.minute;
        edit(self.threads.entry(id.into()).or_default(), minute);
        self.evaluate();
    }

    fn focus(&mut self, next: bool) {
        if self.focused == next {
            return;
        }
        self.focused = next;
        if !self.focused {
            return;
        }
        self.notifications.clear();
        if self.unseen > 0 {
            self.unseen = 0;
            self.badge = Some(0);
        }
    }

    /// The device's mode set to `next`.
    fn choose(&mut self, next: &str) {
        if next == self.mode {
            return;
        }
        if has_system_notifications(next) && !has_system_notifications(&self.mode) && !self.allowed
        {
            self.toast(Toast {
                kind: "warning".into(),
                title: "Notifications are not allowed".into(),
                description: "Allow notifications for HAL-C2 in your system settings, then choose \
                              this option again. Sound only is still available."
                    .into(),
                key: String::new(),
            });
            return;
        }
        self.mode = next.into();
        self.notifications.clear();
        self.settle();
    }

    fn toggle_mute(&mut self, key: &str) {
        if key.is_empty() {
            return;
        }
        if !self.muted.remove(key) {
            self.muted.insert(key.into());
        }
    }
}

/// The desktop's notification service, sound and badge.
#[derive(Default)]
struct Platform_ {
    allowed: Cell<bool>,
    enabled: Cell<bool>,
    shown: RefCell<BTreeMap<String, (String, String)>>,
    sounds: RefCell<Vec<String>>,
    badge: Cell<Option<u32>>,
}

impl Presenter for Platform_ {
    fn show(&self, key: &str, title: &str, body: &str, _silent: bool) -> bool {
        if !self.enabled.get() || !self.allowed.get() {
            return false;
        }
        self.shown
            .borrow_mut()
            .insert(key.into(), (title.into(), body.into()));
        true
    }
    fn clear(&self) {
        self.shown.borrow_mut().clear();
    }
    fn set_enabled(&self, enabled: bool) {
        self.enabled.set(enabled);
        if !enabled {
            self.shown.borrow_mut().clear();
        }
    }
    fn play(&self, kind: &str) {
        self.sounds.borrow_mut().push(kind.into());
    }
    fn permitted(&self) -> Option<bool> {
        Some(self.allowed.get())
    }
}

impl BadgeService for Platform_ {
    fn show(&self, count: u32) {
        self.badge.set(Some(count));
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Kind {
    Start,
    Complete,
    Ask,
    Answer,
    Fail,
    Archive,
}

#[derive(Clone, Debug)]
enum Op {
    Change {
        kind: Kind,
        pending: &'static str,
        error: &'static str,
        thread: usize,
    },
    Arrive(&'static str),
    Focus(bool),
    Mode(&'static str),
    InApp(bool),
    Allow(bool),
    Mute(usize),
    MuteShown,
    Navigate(Option<usize>),
    ClickToast,
    ClickNotification(usize),
}

fn op() -> impl Strategy<Value = Op> {
    let kind = prop_oneof![
        2 => Just(Kind::Start),
        2 => Just(Kind::Complete),
        1 => Just(Kind::Ask),
        1 => Just(Kind::Answer),
        1 => Just(Kind::Fail),
        1 => Just(Kind::Archive),
    ];
    let pending = prop_oneof![Just("approval"), Just("input")];
    let error = prop_oneof![Just("provider_error"), Just("usage_limit")];
    let mode = prop_oneof![
        Just(MODES[0]),
        Just(MODES[1]),
        Just(MODES[2]),
        Just(MODES[3])
    ];
    prop_oneof![
        4 => (kind, pending, error, 0usize..4)
            .prop_map(|(kind, pending, error, thread)| Op::Change { kind, pending, error, thread }),
        1 => prop_oneof![Just(""), Just("running"), Just("completed"), Just("failed")].prop_map(Op::Arrive),
        1 => any::<bool>().prop_map(Op::Focus),
        1 => mode.prop_map(Op::Mode),
        1 => any::<bool>().prop_map(Op::InApp),
        1 => any::<bool>().prop_map(Op::Allow),
        1 => (0usize..4).prop_map(Op::Mute),
        1 => Just(Op::MuteShown),
        1 => prop_oneof![Just(None), (0usize..4).prop_map(Some)].prop_map(Op::Navigate),
        1 => Just(Op::ClickToast),
        1 => (0usize..4).prop_map(Op::ClickNotification),
    ]
}

struct World {
    hub: Hub,
    platform: Rc<Platform_>,
    model: Model,
}

impl World {
    fn new(case: u64, mode: &'static str, in_app: bool) -> World {
        let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"))
            .join("hub-alerts-parity")
            .join(case.to_string());
        let _ = std::fs::remove_dir_all(&dir);
        let hub = Hub::with(Launch {
            config_dir: Some(dir),
            ..Launch::default()
        });
        let platform = Rc::new(Platform_::default());
        platform.allowed.set(true);
        let presenter: Rc<dyn Presenter> = platform.clone();
        Platform::of(&hub.engine).set_badge(platform.clone());
        hub.with_controller::<AlertController, _>(|alerts, engine| {
            alerts.set_presenter(presenter);
            alerts.set_focused(engine, true);
        });
        hub.mc.set_ready(&hub.engine, true);

        let titles = ["Login", "Cart", "Checkout"];
        let threads = IDS
            .iter()
            .zip(titles)
            .map(|(id, title)| {
                (
                    (*id).to_owned(),
                    Thread {
                        title: title.into(),
                        ..Thread::default()
                    },
                )
            })
            .collect();
        let mut model = Model {
            threads,
            seen: BTreeMap::new(),
            mode: "off".into(),
            in_app: false,
            focused: true,
            allowed: true,
            muted: BTreeSet::new(),
            route: String::new(),
            minute: 0,
            sounds: Vec::new(),
            notifications: BTreeMap::new(),
            badge: None,
            unseen: 0,
            toasts: Vec::new(),
        };
        let world = World {
            hub,
            platform,
            model: model.clone(),
        };
        world.route(None);
        world.hand_over(&model);
        // Each case starts with alerts on as often as not.
        world.set("notificationMode", json!(mode));
        world.set("inAppNotificationsEnabled", json!(in_app));
        model.choose(mode);
        model.in_app = in_app;
        model.settle();
        let world = World { model, ..world };
        world.hand_over(&world.model);
        world.check();
        world
    }

    fn set(&self, key: &str, value: serde_json::Value) {
        Settings::of(&self.hub.engine).set(&self.hub.engine, key, value);
    }

    /// The store hands the alerts the model's threads.
    fn hand_over(&self, model: &Model) {
        let threads = model
            .threads
            .iter()
            .map(|(id, thread)| thread.alert_thread(id))
            .collect();
        self.hub
            .with_controller::<AlertController, _>(|alerts, engine| {
                alerts.set_threads(engine, threads)
            });
    }

    fn route(&self, id: Option<&str>) {
        self.hub
            .with_controller::<Navigation, _>(|navigation, engine| {
                navigation.open(
                    engine,
                    match id {
                        Some(id) => Route::Thread(key_of(id)),
                        None => Route::Usage,
                    },
                )
            });
    }

    fn id(&self, index: usize) -> String {
        let mut ids: Vec<String> = IDS.iter().map(|s| (*s).to_owned()).collect();
        if self.model.threads.contains_key(LATE) {
            ids.push(LATE.into());
        }
        ids[index % ids.len()].clone()
    }

    fn toasts(&self) -> Vec<Toast> {
        self.hub.published("toasts")["items"]
            .as_array()
            .cloned()
            .unwrap_or_default()
            .iter()
            .map(|item| Toast {
                kind: item["type"].as_str().unwrap_or_default().into(),
                title: item["title"].as_str().unwrap_or_default().into(),
                description: item["description"].as_str().unwrap_or_default().into(),
                key: String::new(),
            })
            .collect()
    }

    fn mute_command(&self) -> (String, bool) {
        let row = Commands::of(&self.hub.engine)
            .rows()
            .into_iter()
            .find(|r| r.command == TOGGLE_MUTE)
            .expect("the mute command is there");
        (row.title, row.listed)
    }

    fn check(&self) {
        let model = &self.model;
        let p = &self.platform;
        assert_eq!(*p.sounds.borrow(), model.sounds, "sounds");
        assert_eq!(*p.shown.borrow(), model.notifications, "notifications");
        assert_eq!(p.badge.get(), model.badge, "badge");
        let mut toasts = self.toasts();
        for (shown, expected) in toasts.iter_mut().zip(&model.toasts) {
            shown.key = expected.key.clone();
        }
        assert_eq!(toasts, model.toasts, "toasts");
        let route = self.hub.published("route")["threadKey"]
            .as_str()
            .unwrap_or_default()
            .to_owned();
        assert_eq!(route, model.route, "route");
        let (focused, mode) = self.hub.with_controller::<AlertController, _>(|alerts, _| {
            (alerts.focused(), alerts.mode().to_owned())
        });
        assert_eq!(focused, model.focused);
        assert_eq!(mode, model.mode, "the mode in effect");
        let settings = Settings::of(&self.hub.engine);
        assert_eq!(
            settings.setting(&self.hub.engine, "notificationMode"),
            Some(json!(model.mode)),
            "the mode kept"
        );
        assert_eq!(
            settings.setting(&self.hub.engine, "inAppNotificationsEnabled") == Some(json!(true)),
            model.in_app
        );
        assert_eq!(
            p.enabled.get(),
            has_system_notifications(&model.mode),
            "the presenter's enabled"
        );
        for id in model.threads.keys() {
            let muted = self
                .hub
                .with_controller::<AlertController, _>(|alerts, _| alerts.is_muted(&key_of(id)));
            assert_eq!(muted, model.muted.contains(&key_of(id)), "{id} muted");
        }
        let kept = settings
            .device_value(MUTED_KEY)
            .unwrap_or_else(|| json!([]));
        assert_eq!(kept, json!(model.muted.iter().collect::<Vec<_>>()));
        let (title, listed) = self.mute_command();
        assert_eq!(listed, !model.route.is_empty());
        assert_eq!(
            title,
            if model.muted.contains(&model.route) {
                "Unmute alerts for this thread"
            } else {
                "Mute alerts for this thread"
            }
        );
    }

    fn step(&mut self, op: Op) {
        match op {
            Op::Change {
                kind,
                pending,
                error,
                thread,
            } => {
                let id = self.id(thread);
                let running = self.model.threads[&id].status == "running";
                let valid = match kind {
                    Kind::Complete | Kind::Ask | Kind::Fail => running,
                    Kind::Answer => !self.model.threads[&id].pending.is_empty(),
                    _ => true,
                };
                if !valid {
                    return;
                }
                self.model.change(&id, |thread, minute| match kind {
                    Kind::Start => {
                        thread.runs += 1;
                        thread.status = "running".into();
                        thread.pending.clear();
                        thread.error_class.clear();
                        thread.completed_at = None;
                    }
                    Kind::Complete => {
                        thread.status = "completed".into();
                        thread.pending.clear();
                        thread.completed_at = Some(minute);
                    }
                    Kind::Ask => thread.pending = pending.into(),
                    Kind::Answer => thread.pending.clear(),
                    Kind::Fail => {
                        thread.status = "failed".into();
                        thread.pending.clear();
                        thread.error_class = error.into();
                        thread.completed_at = Some(minute);
                    }
                    Kind::Archive => thread.archived = !thread.archived,
                });
                self.hand_over(&self.model);
            }
            Op::Arrive(status) => {
                if self.model.threads.contains_key(LATE) {
                    return;
                }
                self.model.change(LATE, |thread, minute| {
                    thread.title = "Late".into();
                    if status.is_empty() {
                        return;
                    }
                    thread.runs = 1;
                    thread.status = status.into();
                    if status != "running" {
                        thread.completed_at = Some(minute);
                    }
                    if status == "failed" {
                        thread.error_class = "provider_error".into();
                    }
                });
                self.hand_over(&self.model);
            }
            Op::Focus(focused) => {
                self.model.focus(focused);
                self.hub
                    .with_controller::<AlertController, _>(|alerts, engine| {
                        alerts.set_focused(engine, focused)
                    });
            }
            Op::Mode(mode) => {
                self.model.choose(mode);
                self.set("notificationMode", json!(mode));
            }
            Op::InApp(in_app) => {
                if self.model.in_app != in_app {
                    self.model.in_app = in_app;
                    self.model.settle();
                }
                self.set("inAppNotificationsEnabled", json!(in_app));
            }
            Op::Allow(allowed) => {
                self.model.allowed = allowed;
                self.platform.allowed.set(allowed);
            }
            Op::Mute(thread) => {
                let key = key_of(&self.id(thread));
                self.model.toggle_mute(&key);
                let muted = self.model.muted.contains(&key);
                self.hub
                    .with_controller::<AlertController, _>(|alerts, engine| {
                        alerts.set_muted(engine, &key, muted)
                    });
            }
            Op::MuteShown => {
                let route = self.model.route.clone();
                self.model.toggle_mute(&route);
                assert!(Commands::of(&self.hub.engine).run(&self.hub.engine, TOGGLE_MUTE));
            }
            Op::Navigate(thread) => {
                let id = thread.map(|index| self.id(index));
                self.model.route = id.as_deref().map(key_of).unwrap_or_default();
                self.route(id.as_deref());
            }
            Op::ClickToast => {
                let at = self.model.toasts.iter().position(|t| !t.key.is_empty());
                if let Some(at) = at {
                    let toast = self.model.toasts.remove(at);
                    self.model.route = toast.key;
                }
                let ran = self.hub.with_controller::<Toasts, _>(|toasts, engine| {
                    toasts.run_action(engine, OPEN_THREAD)
                });
                assert_eq!(ran, at.is_some());
            }
            Op::ClickNotification(thread) => {
                let key = key_of(&self.id(thread));
                let opens = has_system_notifications(&self.model.mode);
                if opens {
                    self.model.route = key.clone();
                }
                let opened = self
                    .hub
                    .with_controller::<AlertController, _>(|alerts, engine| {
                        alerts.open_thread(engine, &key)
                    });
                assert_eq!(opened, opens);
            }
        }
    }
}

thread_local! {
    static CASE: Cell<u64> = const { Cell::new(0) };
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 48, ..ProptestConfig::default() })]

    #[test]
    fn alerts_are_what_the_model_says_however_threads_focus_and_settings_change(
        mode in prop_oneof![Just(MODES[0]), Just(MODES[1]), Just(MODES[2]), Just(MODES[3])],
        in_app in any::<bool>(),
        ops in proptest::collection::vec(op(), 1..40),
    ) {
        let case = CASE.with(|c| { c.set(c.get() + 1); c.get() });
        let mut world = World::new(case, mode, in_app);
        for op in ops {
            world.step(op);
            world.check();
        }
    }
}
