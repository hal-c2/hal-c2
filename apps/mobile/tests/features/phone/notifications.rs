//! Alerts and the ongoing activity card (features/mobile/notifications.feature),
//! as mobile-qt's NotificationSteps: the phone's Settings → Notifications
//! touched as the user does, the MC's side of push as
//! apps/server-ex/lib/hal_c2/push decides it (what it pushes, to which
//! endpoint, held for quiet hours or a mute), and what the system shows of
//! it ([`FakePushSystem`]). A push travels as the real one does: encrypted
//! to the phone's keys, and handed over when a step lets the distributor
//! deliver.

use std::cell::{Cell, RefCell};
use std::collections::{BTreeMap, HashMap};
use std::path::PathBuf;
use std::rc::Rc;

use base64::Engine as _;
use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use chrono::{DateTime, Duration, NaiveTime, TimeZone, Utc};
use hal_c2_mobile::push_inbox::{self, ActivityRow, Device, Inbox};
use hal_c2_mobile::push_system::{Answered, Changed, Distributor, Permission, PushSystem};
use hal_c2_shell::bridge::Bridge;
use ljos::ljos_engine::WeakEngine;
use ljos::prelude::{ApplicationState, Engine, ObjectId};
use serde_json::{Map, Value as Json, json};

use crate::fake_mc::{FakeMc, Rpc};
use crate::gherkin::Table;
use crate::harness::{Captures, Failure, Outcome, Q, Steps, show, text};
use crate::phone::PhoneWorld;
use crate::phone::home::home_more;
use crate::phone::pairing::thread_list;
use crate::phone::thread::{data_of, have_thread, open_thread, shown_thread};
use crate::world::World;
use crate::{expect, fail};

const MINUTE: i64 = 60 * 1000;

// The phone's system.

/// A notification the system shows: an alert, or the activity card.
#[derive(Clone)]
pub struct Posted {
    pub effect: Json,
    pub at: i64,
}

/// The phone's system as far as notifications go (src/push_system.rs):
/// the permission and what the user answers when asked, the UnifiedPush
/// distributors installed and what reaches this phone through them, and
/// the notifications on screen. What PushReceiver.java and
/// DismissReceiver.java do on a phone, it does with the inbox itself. It
/// outlives the app, as the system does: one a scenario (a World part).
pub struct FakePushSystem {
    data_dir: PathBuf,
    /// false: a build that cannot receive pushes.
    pub installed: Cell<bool>,
    pub android_sdk: Cell<i32>,
    pub granted: Cell<Permission>,
    pub installed_distributors: RefCell<Vec<Distributor>>,
    pub clock: Cell<i64>,
    /// The user force-stopped the app: Android sends it no broadcasts
    /// until it is opened.
    pub force_stopped: Cell<bool>,
    /// The lock screen shows notifications' public versions alone.
    pub hide_sensitive: Cell<bool>,
    pub settings_opened: Cell<u32>,
    pub live_update_settings_opened: Cell<u32>,
    /// The distributor the phone is registered with, and how often it asked.
    pub subscribed: RefCell<String>,
    pub subscriptions: Cell<u32>,
    pub channels: RefCell<Vec<Json>>,
    /// Every alert posted, in order, and the ones still on screen.
    pub alerts_posted: RefCell<Vec<Posted>>,
    pub alerts_shown: RefCell<Vec<Posted>>,
    pub cards_posted: RefCell<Vec<Posted>>,
    /// Messages on their way through the distributor: (endpoint, body).
    pub in_flight: RefCell<Vec<(String, Vec<u8>)>>,
    card: RefCell<Option<Posted>>,
    answer: RefCell<Option<Answered>>,
    changed: RefCell<Option<Changed>>,
    /// The app's engine, while it runs: where the distributor's answer
    /// goes. Weak: the engine holds this push system, and a strong one
    /// back would keep every scenario's engine alive.
    engine: RefCell<Option<WeakEngine>>,
}

fn ntfy() -> Distributor {
    Distributor {
        id: "io.heckel.ntfy".into(),
        label: "ntfy".into(),
    }
}

impl FakePushSystem {
    /// What the lock screen shows of a posted alert or card, as Android
    /// does: nothing of a secret one; a private one's public version while
    /// sensitive content is hidden; otherwise all of it.
    pub fn on_lock_screen(&self, item: &Json) -> String {
        match item["visibility"].as_str() {
            Some("secret") => String::new(),
            Some("private") if self.hide_sensitive.get() => {
                format!(
                    "{}\n{}",
                    text(&item["publicTitle"]),
                    text(&item["publicText"])
                )
            }
            _ => {
                let mut all = item.clone();
                if let Some(fields) = all.as_object_mut() {
                    fields.remove("publicTitle");
                    fields.remove("publicText");
                }
                all.to_string()
            }
        }
    }

    fn new(data_dir: PathBuf) -> FakePushSystem {
        FakePushSystem {
            data_dir,
            installed: Cell::new(true),
            android_sdk: Cell::new(35),
            granted: Cell::new(Permission::Ask),
            installed_distributors: RefCell::new(vec![ntfy()]),
            clock: Cell::new(
                DateTime::parse_from_rfc3339("2026-09-23T10:00:00Z")
                    .expect("a time")
                    .timestamp_millis(),
            ),
            force_stopped: Cell::new(false),
            hide_sensitive: Cell::new(false),
            settings_opened: Cell::new(0),
            live_update_settings_opened: Cell::new(0),
            subscribed: RefCell::new(String::new()),
            subscriptions: Cell::new(0),
            channels: RefCell::new(Vec::new()),
            alerts_posted: RefCell::new(Vec::new()),
            alerts_shown: RefCell::new(Vec::new()),
            cards_posted: RefCell::new(Vec::new()),
            in_flight: RefCell::new(Vec::new()),
            card: RefCell::new(None),
            answer: RefCell::new(None),
            changed: RefCell::new(None),
            engine: RefCell::new(None),
        }
    }

    /// The address `distributor` gives this phone.
    pub fn endpoint_of(distributor: &str) -> String {
        if distributor == "io.heckel.ntfy" {
            "https://ntfy.sh/upPhoneA1".into()
        } else {
            format!("https://push.example.org/{distributor}/phone")
        }
    }

    fn inbox(&self) -> Inbox {
        Inbox::new(&self.data_dir)
    }

    fn tick(&self, ms: i64) {
        self.clock.set(self.clock.get() + ms);
    }

    pub fn asking(&self) -> bool {
        self.answer.borrow().is_some()
    }

    /// The user answers the system's prompt.
    pub fn answer(&self, allow: bool) {
        let permission = if allow {
            Permission::Granted
        } else {
            Permission::Denied
        };
        self.granted.set(permission);
        let answered = self.answer.borrow_mut().take();
        let engine = self.engine.borrow().as_ref().and_then(WeakEngine::upgrade);
        if let (Some(answered), Some(engine)) = (answered, engine) {
            answered(&engine, permission);
        }
    }

    /// The activity card on screen, until it times out.
    pub fn card(&self) -> Option<Json> {
        let card = self.card.borrow();
        let posted = card.as_ref()?;
        let timeout = posted.effect["timeoutMs"].as_f64().unwrap_or(0.0) as i64;
        if timeout > 0 && self.clock.get() >= posted.at + timeout {
            return None;
        }
        Some(posted.effect.clone())
    }

    /// The user swipes the card away, or taps its dismiss action.
    pub fn dismiss_card(&self) {
        *self.card.borrow_mut() = None;
        self.show(&self.inbox().dismiss());
    }

    /// The user taps an alert: it goes, and its link (if any) is what opens.
    pub fn tap_alert(&self, index: usize) -> String {
        let link = text(&self.alerts_shown.borrow()[index].effect["link"]);
        if !link.is_empty() {
            self.alerts_shown.borrow_mut().remove(index);
        }
        link
    }

    /// What a distributor hands the phone reaches PushReceiver when it is
    /// registered with that distributor and Android lets it run.
    pub fn deliver(&self) {
        let pending = std::mem::take(&mut *self.in_flight.borrow_mut());
        for (endpoint, body) in pending {
            let subscribed = self.subscribed.borrow().clone();
            if self.force_stopped.get()
                || subscribed.is_empty()
                || endpoint != Self::endpoint_of(&subscribed)
            {
                continue;
            }
            let effects = self.inbox().receive(
                &body,
                &Device {
                    now: self.clock.get(),
                    foreground: push_inbox::foreground(),
                    permitted: self.permission() == Permission::Granted,
                    sdk: self.sdk(),
                },
            );
            self.show(&effects);
        }
    }

    /// The user opens the app, which Android lets run again.
    pub fn opened(&self, engine: &Engine) {
        self.force_stopped.set(false);
        *self.engine.borrow_mut() = Some(engine.downgrade());
        *self.answer.borrow_mut() = None;
    }

    /// The user force-stops it: Android forgets what the distributor had
    /// of it.
    pub fn force_stop(&self) {
        self.force_stopped.set(true);
        self.subscribed.borrow_mut().clear();
    }
}

impl PushSystem for FakePushSystem {
    fn supported(&self) -> bool {
        self.installed.get()
    }

    fn sdk(&self) -> i32 {
        if self.installed.get() {
            self.android_sdk.get()
        } else {
            0
        }
    }

    fn permission(&self) -> Permission {
        if self.installed.get() {
            self.granted.get()
        } else {
            Permission::Denied
        }
    }

    fn request_permission(&self, _engine: &Engine, answered: Answered) {
        *self.answer.borrow_mut() = Some(answered);
    }

    fn open_settings(&self) {
        self.settings_opened.set(self.settings_opened.get() + 1);
    }

    fn open_live_update_settings(&self) {
        self.live_update_settings_opened
            .set(self.live_update_settings_opened.get() + 1);
    }

    fn distributors(&self) -> Vec<Distributor> {
        if self.installed.get() {
            self.installed_distributors.borrow().clone()
        } else {
            Vec::new()
        }
    }

    fn subscribe(&self, distributor: &str) {
        *self.subscribed.borrow_mut() = distributor.to_owned();
        self.subscriptions.set(self.subscriptions.get() + 1);
        // The distributor answers with NEW_ENDPOINT, which PushReceiver
        // writes; once the controller that asked is free again.
        let Some(engine) = self.engine.borrow().as_ref().and_then(WeakEngine::upgrade) else {
            return;
        };
        let distributor = distributor.to_owned();
        let data_dir = self.data_dir.clone();
        let changed = self.changed.borrow().clone();
        let subscribed = self.subscribed.as_ptr();
        let _ = subscribed;
        Bridge::of(&engine).defer(&engine, move |engine| {
            Inbox::new(&data_dir).set_value("endpoint", json!(Self::endpoint_of(&distributor)));
            if let Some(changed) = changed {
                changed(engine);
            }
        });
    }

    fn unsubscribe(&self) {
        self.subscribed.borrow_mut().clear();
    }

    fn show(&self, effects: &Json) {
        if let Some(channels) = effects.get("channels").and_then(Json::as_array) {
            *self.channels.borrow_mut() = channels.clone();
        }
        if effects["cancelCard"].as_bool() == Some(true) {
            *self.card.borrow_mut() = None;
        }
        let at = self.clock.get();
        if let Some(alert) = effects
            .get("alert")
            .filter(|a| a.as_object().is_some_and(|o| !o.is_empty()))
        {
            self.alerts_posted.borrow_mut().push(Posted {
                effect: alert.clone(),
                at,
            });
            let mut shown = self.alerts_shown.borrow_mut();
            shown.retain(|one| one.effect["id"] != alert["id"]);
            shown.push(Posted {
                effect: alert.clone(),
                at,
            });
        }
        if let Some(card) = effects
            .get("card")
            .filter(|c| c.as_object().is_some_and(|o| !o.is_empty()))
        {
            let posted = Posted {
                effect: card.clone(),
                at,
            };
            self.cards_posted.borrow_mut().push(posted.clone());
            *self.card.borrow_mut() = Some(posted);
        }
    }

    fn now(&self) -> i64 {
        self.clock.get()
    }

    fn set_changed(&self, changed: Changed) {
        *self.changed.borrow_mut() = Some(changed);
    }
}

/// The scenario's push system (a World part).
#[derive(Default)]
pub struct PushDevice(Option<Rc<FakePushSystem>>);

/// The phone's push system, made with the scenario's home.
pub fn system(world: &mut World) -> Rc<FakePushSystem> {
    let data = world.home_dir().join("data");
    let device = world.part::<PushDevice>();
    device
        .0
        .get_or_insert_with(|| Rc::new(FakePushSystem::new(data)))
        .clone()
}

/// What surface::start gives the phone: the scenario's push system, which
/// the app just opened.
pub fn install(world: &mut World, engine: &Engine) {
    let system = system(world);
    system.opened(engine);
    hal_c2_mobile::notifications::set_system(engine, system);
}

// The app's place on screen.

/// The app leaves the screen.
pub fn background(world: &mut World) -> Outcome {
    if !world.running() {
        return Ok(());
    }
    ljos::testing::set_application_state(world.engine(), ApplicationState::Suspended);
    world.pump()
}

/// The app comes to the front.
pub fn foreground(world: &mut World) -> Outcome {
    if !world.running() {
        return Ok(());
    }
    ljos::testing::set_application_state(world.engine(), ApplicationState::Active);
    world.pump()
}

// The MC's side of push.

struct Sent {
    endpoint: String,
    message: Json,
    body: Vec<u8>,
}

#[derive(Default)]
struct FakePush {
    registration: Json,
    /// The last registration the phone made, kept after it unregisters,
    /// as an MC that never heard it would.
    last_registration: Json,
    registrations: u32,
    unregistrations: u32,
    /// Every push, in order: where it went and what it said.
    sent: Vec<Sent>,
    /// Alerts waiting for quiet hours to end.
    held: Vec<Json>,
    /// What the MC's activity rows have of each thread.
    phases: BTreeMap<String, ActivityRow>,
    runs: HashMap<String, String>,
    run_count: u32,
    /// The thread "the agent" works in.
    current: String,
    /// "the app is in the foreground": agents' events leave it there.
    keep_foreground: bool,
    dispatching: bool,
    providers: bool,
    sent_work: u32,
    /// An alert a step is still putting together.
    draft: Json,
    /// Where the app was before the user tapped an alert.
    route_before: Json,
    thread_before: String,
    /// The phone's system, for the MC's effects.
    system: Option<Rc<FakePushSystem>>,
}

fn registered(fake: &FakePush) -> bool {
    fake.registration.as_object().is_some_and(|o| !o.is_empty())
}

fn pushes(mc: &mut FakeMc) {
    mc.on_rpc("hal-c2.registerPush", |mc, rpc: &Rpc| {
        let fake = mc.part::<FakePush>();
        fake.registration = rpc.payload.clone();
        fake.last_registration = rpc.payload.clone();
        fake.registrations += 1;
        mc.reply(rpc, json!({}));
        Ok(())
    });
    mc.on_rpc("hal-c2.unregisterPush", |mc, rpc: &Rpc| {
        let fake = mc.part::<FakePush>();
        fake.registration = Json::Null;
        fake.unregistrations += 1;
        mc.reply(rpc, json!({}));
        Ok(())
    });
}

fn push_of(world: &mut World) -> &mut FakePush {
    let system = system(world);
    let fake = world.mc.part::<FakePush>();
    fake.system.get_or_insert(system);
    fake
}

fn iso(ms: i64) -> String {
    Utc.timestamp_millis_opt(ms)
        .single()
        .expect("a time")
        .format("%Y-%m-%dT%H:%M:%S%.3fZ")
        .to_string()
}

fn from_base64_url(value: &Json) -> Vec<u8> {
    URL_SAFE_NO_PAD
        .decode(value.as_str().unwrap_or_default().trim_end_matches('='))
        .unwrap_or_default()
}

fn screen_texts(world: &World) -> String {
    world.texts().join(" | ")
}

fn notifications(world: &World) -> Json {
    world.state("notifications")
}

fn sync(world: &mut World) -> Outcome {
    if world.is_open() {
        world.sync()?;
    }
    Ok(())
}

/// The distributor hands over what reached it, as far as Android lets it.
fn flush(world: &mut World) -> Outcome {
    sync(world)?;
    system(world).deliver();
    Ok(())
}

/// The MC pushes `message` to the phone it has registered, if any.
fn push_on(mc: &mut FakeMc, mut message: Map<String, Json>) -> Outcome {
    let fake = mc.part::<FakePush>();
    if !registered(fake) {
        return Ok(());
    }
    let system = fake.system.clone().expect("the phone's push system");
    message.insert("v".into(), json!(1));
    message
        .entry("sentAt")
        .or_insert(json!(system.clock.get() as f64));
    if fake.registration["liveActivity"].as_bool() == Some(true)
        && !message.contains_key("activity")
    {
        message.insert(
            "activity".into(),
            push_inbox::activity(fake.phases.values().cloned().collect(), system.clock.get()),
        );
    }
    let keys = &fake.registration["keys"];
    let message = Json::Object(message);
    let body = hal_c2_mobile::push_crypto::encrypt(
        message.to_string().as_bytes(),
        &from_base64_url(&keys["p256dh"]),
        &from_base64_url(&keys["auth"]),
    );
    expect!(
        !body.is_empty(),
        "the push could not be encrypted to the phone's keys {}",
        show(keys)
    );
    let endpoint = text(&fake.registration["endpoint"]);
    fake.sent.push(Sent {
        endpoint: endpoint.clone(),
        message,
        body: body.clone(),
    });
    system.in_flight.borrow_mut().push((endpoint, body));
    Ok(())
}

fn push_to_phone(world: &mut World, message: Json) -> Outcome {
    sync(world)?;
    push_of(world);
    push_on(
        &mut world.mc,
        message.as_object().cloned().unwrap_or_default(),
    )
}

/// The same push again, as a distributor that retries delivers it.
fn deliver_again(world: &mut World) -> Outcome {
    flush(world)?;
    let fake = push_of(world);
    let Some(last) = fake.sent.last() else {
        fail!("the MC has pushed nothing");
    };
    let again = (last.endpoint.clone(), last.body.clone());
    system(world).in_flight.borrow_mut().push(again);
    Ok(())
}

/// The phone's quiet hours as the MC has them: whether `at` falls in them.
fn quiet(registration: &Json, at: i64) -> bool {
    let Some(hours) = registration["quietHours"].as_object() else {
        return false;
    };
    let offset = hours
        .get("utcOffsetMinutes")
        .and_then(Json::as_i64)
        .unwrap_or(0);
    let minute = ((at.div_euclid(MINUTE) + offset) % 1440 + 1440) % 1440;
    let start = hours.get("start").and_then(Json::as_i64).unwrap_or(0);
    let end = hours.get("end").and_then(Json::as_i64).unwrap_or(0);
    if start < end {
        minute >= start && minute < end
    } else {
        minute >= start || minute < end
    }
}

/// What the MC pushes for these alerts (`kind` completed, failed,
/// approval or input): one alert, or one for all of them; nothing for a
/// muted thread, and held while quiet hours last.
fn alert(world: &mut World, mut due: Vec<Json>) -> Outcome {
    sync(world)?;
    let environment = world.mc.environment_id.clone();
    let clock = system(world).clock.get();
    let fake = push_of(world);
    let muted = fake.registration["mutedThreads"]
        .as_array()
        .cloned()
        .unwrap_or_default();
    due.retain(|one| !muted.contains(&json!(format!("{environment}:{}", text(&one["threadId"])))));
    if quiet(&fake.registration, clock) {
        let through = fake.registration["quietHours"]["allowApprovals"].as_bool() == Some(true);
        let mut now = Vec::new();
        for one in due {
            if through && one["kind"] == "approval" {
                now.push(one);
            } else {
                fake.held.push(one);
            }
        }
        due = now;
    }
    let Some(first) = due.first() else {
        return Ok(());
    };
    let mut pushed = first.as_object().cloned().unwrap_or_default();
    if due.len() > 1 {
        let ids: Vec<String> = due.iter().map(|one| text(&one["id"])).collect();
        let titles: Vec<String> = due.iter().map(|one| text(&one["title"])).collect();
        pushed.insert(
            "id".into(),
            json!(format!("grouped:{}", STANDARD.encode(ids.join("\n")))),
        );
        pushed.insert("kind".into(), json!("grouped"));
        pushed.insert(
            "title".into(),
            json!(format!("{} agents finished", due.len())),
        );
        pushed.insert("body".into(), json!(titles.join("\n")));
    }
    push_to_phone(world, json!({"alert": pushed}))
}

/// The clock moves on; alerts quiet hours held go once they end.
fn advance(world: &mut World, ms: i64) -> Outcome {
    let system = system(world);
    system.tick(ms);
    let fake = push_of(world);
    if fake.held.is_empty() || quiet(&fake.registration, system.clock.get()) {
        return Ok(());
    }
    for one in std::mem::take(&mut fake.held) {
        push_to_phone(world, json!({"alert": one}))?;
    }
    Ok(())
}

fn minutes_of(time: &str) -> Outcome<i64> {
    let at = NaiveTime::parse_from_str(time, "%H:%M")
        .map_err(|_| Failure(format!("{time} is not a time of day")))?;
    Ok(i64::from(chrono::Timelike::num_seconds_from_midnight(&at)) / 60)
}

/// The clock moves on to `time` by the phone's own clock, the next one
/// there is.
fn advance_to(world: &mut World, time: &str) -> Outcome {
    let offset = push_of(world).registration["quietHours"]["utcOffsetMinutes"]
        .as_i64()
        .unwrap_or(0);
    let clock = system(world).clock.get();
    let day = clock.div_euclid(1440 * MINUTE) * 1440 * MINUTE;
    let mut at = day - 1440 * MINUTE + minutes_of(time)? * MINUTE - offset * MINUTE;
    while at <= clock {
        at += 1440 * MINUTE;
    }
    advance(world, at - clock)
}

fn project_title(mc: &FakeMc, thread: &str) -> String {
    let project = text(
        &mc.threads
            .get(thread)
            .map_or(Json::Null, |t| t["projectId"].clone()),
    );
    mc.projects
        .get(&project)
        .map(|p| text(&p["title"]))
        .filter(|t| !t.is_empty())
        .unwrap_or(project)
}

/// Changes the MC's row for `thread` and sends it.
fn update_row(mc: &mut FakeMc, thread: &str, change: Json) {
    let row = mc
        .threads
        .entry(thread.to_owned())
        .or_insert_with(|| json!({"id": thread}));
    if let (Some(fields), Some(change)) = (row.as_object_mut(), change.as_object()) {
        for (key, value) in change {
            fields.insert(key.clone(), value.clone());
        }
    }
    let row = row.clone();
    mc.send_row(thread, &row);
}

/// A thread's work moves to `phase` (the MC's activity phases) on the MC:
/// its row, and the activity it pushes from.
fn set_phase_on(mc: &mut FakeMc, thread: &str, phase: &str) {
    let fake = mc.part::<FakePush>();
    let system = fake.system.clone().expect("the phone's push system");
    // Each change a moment after the last, so pushes about it are told
    // apart by when they were sent.
    system.tick(1000);
    let now = system.clock.get();
    let previous = fake
        .phases
        .get(thread)
        .map(|row| row.phase.clone())
        .unwrap_or_default();
    let finished = phase == "completed" || phase == "failed";
    if !fake.runs.contains_key(thread)
        || (!finished && (previous.is_empty() || previous == "completed" || previous == "failed"))
    {
        fake.run_count += 1;
        let run = format!("run-{}", fake.run_count);
        fake.runs.insert(thread.to_owned(), run);
    }
    let run = fake.runs[thread].clone();
    let mut row =
        json!({"latestRunId": run, "updatedAt": iso(now), "latestRunRequestedAt": iso(now)});
    if finished {
        row["status"] = json!(phase);
        row["activeRunId"] = Json::Null;
        row["latestRunCompletedAt"] = json!(iso(now));
        row["pendingRuntimeRequest"] = Json::Null;
    } else {
        row["status"] = json!("running");
        row["activeRunId"] = json!(run);
        row["pendingRuntimeRequest"] = match phase {
            "waiting_for_approval" => json!({"kind": "command_approval"}),
            "waiting_for_input" => json!({"kind": "user_input"}),
            _ => Json::Null,
        };
    }
    update_row(mc, thread, row);
    let title = text(&mc.threads[thread]["title"]);
    let project = project_title(mc, thread);
    let environment_id = mc.environment_id.clone();
    mc.part::<FakePush>().phases.insert(
        thread.to_owned(),
        ActivityRow {
            phase: phase.to_owned(),
            title,
            project,
            environment_id,
            thread_id: thread.to_owned(),
            at: now,
        },
    );
}

fn set_phase(world: &mut World, thread: &str, phase: &str) {
    push_of(world);
    set_phase_on(&mut world.mc, thread, phase);
}

/// The alert the MC owes the user for a thread that reached `kind`.
fn due_alert(world: &mut World, thread: &str, kind: &str) -> Json {
    let body = match kind {
        "completed" => "Agent finished",
        "failed" => "Agent failed",
        "approval" => "Approval needed",
        "input" => "Question for you",
        _ => "",
    };
    let environment = world.mc.environment_id.clone();
    let run = push_of(world).runs.get(thread).cloned().unwrap_or_default();
    json!({
        "id": format!("{environment}:{thread}:{kind}:{run}"),
        "kind": kind,
        "title": text(&world.mc.threads[thread]["title"]),
        "body": body,
        "link": format!("hal-c2://thread/{environment}/{thread}"),
        "environmentId": environment,
        "threadId": thread,
    })
}

/// An agent in the thread reaches `event`, and the MC pushes what it owes.
fn agent_event(world: &mut World, thread: &str, event: &str) -> Outcome {
    let (phase, kind) = match event {
        "finishes its turn" => ("completed", "completed"),
        "fails" => ("failed", "failed"),
        "needs approval for a command" | "needs approval" => ("waiting_for_approval", "approval"),
        "asks the user a question" | "needs the user's input" => ("waiting_for_input", "input"),
        _ => fail!("no agent event {event}"),
    };
    push_of(world).current = thread.to_owned();
    set_phase(world, thread, phase);
    let due = due_alert(world, thread, kind);
    alert(world, vec![due])
}

/// An event the user is away for: the app goes to the background first,
/// unless the scenario keeps it in front.
fn away_event(world: &mut World, title: &str, event: &str) -> Outcome {
    if !push_of(world).keep_foreground {
        background(world)?;
    }
    let thread = have_thread(world, title);
    agent_event(world, &thread, event)
}

fn route_kind(world: &World) -> String {
    text(&world.state("route")["kind"])
}

/// The app on its home screen, whatever it showed.
fn go_home(world: &mut World) -> Outcome {
    if !world.is_open() {
        world.open()?;
    }
    foreground(world)?;
    let home = |world: &World| route_kind(world) == "home" && world.find("homeScreen").is_some();
    for _ in 0..6 {
        if home(world) {
            break;
        }
        world.back()?;
        world.sync()?;
    }
    world.wait_until(home, |world| {
        format!("the home screen; the screen says: {}", screen_texts(world))
    })
}

fn object_name(engine: &Engine, item: ObjectId) -> String {
    engine
        .to_js_string(&engine.read_by_name(item, "objectName"))
        .to_string()
}

/// Home's More, Settings, and its Notifications page.
fn open_notification_settings(world: &mut World) -> Outcome {
    open_settings_page(world, "/settings/notifications", "notificationsSettings")
}

/// Home's More, Settings, and the page its row for `to` opens, the page's
/// root named `page`.
pub fn open_settings_page(world: &mut World, to: &str, page: &str) -> Outcome {
    if world.is_open() && world.find(page).is_some() {
        return Ok(());
    }
    go_home(world)?;
    home_more(world, "settings")?;
    world.wait_until(
        |world| world.find("settingsSections").is_some(),
        |world| format!("the settings; the screen says: {}", screen_texts(world)),
    )?;
    let find = |world: &World| {
        world.find_where(|engine, item| {
            object_name(engine, item).starts_with("settingsRow")
                && data_of(world, item, "modelData")["to"] == to
        })
    };
    world.wait_until(
        |world| find(world).is_some(),
        |world| {
            format!(
                "{to} among the settings; the screen says: {}",
                screen_texts(world)
            )
        },
    )?;
    let row = find(world).ok_or_else(|| Failure(format!("no row for {to}")))?;
    world.touch_item(row)?;
    world.wait_until(
        |world| world.find(page).is_some(),
        |world| format!("{page}; the screen says: {}", screen_texts(world)),
    )
}

fn text_of(world: &World, object_name: &str) -> String {
    world
        .find(object_name)
        .map(|item| world.text_of(item, "text"))
        .unwrap_or_default()
}

fn checked(world: &World, object_name: &str) -> Outcome<bool> {
    let item = world.item(object_name)?;
    Ok(world.flag(item, "checked"))
}

/// Waits for `condition`, handing over what reached the distributor
/// meanwhile.
fn wait_for_push(
    world: &mut World,
    mut condition: impl FnMut(&World) -> bool,
    what: impl Fn(&World) -> String,
) -> Outcome {
    let system = system(world);
    world.wait_until(
        move |world| {
            system.deliver();
            condition(world)
        },
        what,
    )
}

fn registration_of(world: &World) -> Json {
    world
        .mc
        .peek::<FakePush>()
        .map_or(Json::Null, |fake| fake.registration.clone())
}

fn has_registration(world: &World) -> bool {
    world.mc.peek::<FakePush>().is_some_and(registered)
}

/// The phone allows HAL-C2's notifications and is registered with the MC.
fn turn_on(world: &mut World) -> Outcome {
    let system = system(world);
    push_of(world);
    if system.granted.get() == Permission::Granted && has_registration(world) {
        return Ok(());
    }
    if !world.is_open() {
        world.open()?;
    }
    foreground(world)?;
    system.granted.set(Permission::Granted);
    world.dispatch("notifications.enable", json!({}))?;
    world.wait_until(has_registration, |world| {
        format!(
            "the phone to register with the MC; notifications are {}",
            show(&notifications(world))
        )
    })
}

fn live_activity_on(world: &mut World) -> Outcome {
    turn_on(world)?;
    if notifications(world)["liveActivity"].as_bool() == Some(true) {
        return Ok(());
    }
    world.dispatch("notifications.setLiveActivity", json!({"on": true}))?;
    world.wait_until(
        |world| notifications(world)["liveActivity"].as_bool() == Some(true),
        |_| "live activity updates to be on".into(),
    )
}

/// The app's process ends and a new one starts, as after the system
/// changes under it; it comes back on its home screen.
fn restart(world: &mut World) -> Outcome {
    world.close()?;
    world.open()?;
    thread_list(world).map(drop)
}

/// The MC turns a message into a run, as its projection does.
fn run_on_messages(world: &mut World) {
    let fake = push_of(world);
    if fake.dispatching {
        return;
    }
    fake.dispatching = true;
    world
        .mc
        .effects
        .push(Rc::new(|mc: &mut FakeMc, command: &Json| {
            if command["type"] != "message.dispatch" {
                return;
            }
            let thread = text(&command["threadId"]);
            mc.part::<FakePush>().current = thread.clone();
            set_phase_on(mc, &thread, "running");
            let _ = push_on(mc, Map::new());
        }));
}

fn dispatches(world: &World, thread: &str) -> usize {
    world
        .mc
        .commands
        .iter()
        .filter(|command| command["type"] == "message.dispatch" && command["threadId"] == thread)
        .count()
}

/// The user opens the thread, types into its composer and sends.
fn send_message(world: &mut World, title: &str) -> Outcome {
    run_on_messages(world);
    if !push_of(world).providers {
        push_of(world).providers = true;
        crate::steps::settings::publish_providers(
            &mut world.mc,
            vec![json!({
                "instanceId": "claudeAgent", "driver": "claudeAgent", "displayName": "Claude",
                "enabled": true, "installed": true, "status": "ready",
                "models": [{"slug": "claude-sonnet", "name": "Sonnet"}],
            })],
        );
    }
    let thread = have_thread(world, title);
    world.phone().thread = thread.clone();
    if shown_thread(world) != title {
        go_home(world)?;
        open_thread(world, title)?;
    }
    world.sync()?;
    let before = dispatches(world, &thread);
    let input = crate::phone::thread::editor(world)?;
    world.touch_item(input)?;
    world.type_text("Make it so")?;
    world.touch("primaryAction")?;
    world.wait_until(
        |world| dispatches(world, &thread) > before,
        |world| {
            format!(
                "the message to reach the MC; the screen says: {}",
                screen_texts(world)
            )
        },
    )?;
    world.sync()
}

/// The card on the lock screen, once what reached the phone is shown;
/// fails when it does not come to satisfy `holds`.
fn await_card(world: &mut World, holds: impl Fn(&Json) -> bool, what: &str) -> Outcome<Json> {
    let system = system(world);
    let watching = system.clone();
    world.wait_until(
        move |_| {
            watching.deliver();
            watching.card().is_some_and(|card| holds(&card))
        },
        |_| {
            let card = system.card();
            format!(
                "{what}; the card is {}",
                card.map_or("not there".into(), |card| show(&card))
            )
        },
    )?;
    Ok(system.card().unwrap_or_default())
}

fn current_card(world: &mut World) -> Outcome<Json> {
    flush(world)?;
    system(world)
        .card()
        .ok_or_else(|| Failure("no activity card is shown".into()))
}

fn mentions(card: &Json, title: &str) -> bool {
    card["title"] == title
        || card["lines"]
            .as_array()
            .is_some_and(|lines| lines.iter().any(|line| text(line).contains(title)))
}

fn shown_alerts(world: &mut World, title: Option<&str>) -> Outcome<Vec<Json>> {
    flush(world)?;
    Ok(system(world)
        .alerts_shown
        .borrow()
        .iter()
        .filter(|posted| title.is_none_or(|title| posted.effect["title"] == title))
        .map(|posted| posted.effect.clone())
        .collect())
}

fn describe_alerts(world: &mut World) -> String {
    let shown: Vec<String> = system(world)
        .alerts_shown
        .borrow()
        .iter()
        .map(|posted| show(&posted.effect))
        .collect();
    if shown.is_empty() {
        "none".into()
    } else {
        shown.join("; ")
    }
}

fn expect_no_alert(world: &mut World) -> Outcome {
    let shown = shown_alerts(world, None)?;
    expect!(
        shown.is_empty(),
        "the phone shows {}",
        describe_alerts(world)
    );
    Ok(())
}

fn expect_alert_for(world: &mut World, title: &str) -> Outcome {
    let shown = shown_alerts(world, Some(title))?;
    expect!(
        !shown.is_empty(),
        "no alert for {title}; the phone shows {}",
        describe_alerts(world)
    );
    Ok(())
}

fn remember_where(world: &mut World) {
    let (route, thread) = (world.state("route"), shown_thread(world));
    let fake = push_of(world);
    fake.route_before = route;
    fake.thread_before = thread;
}

/// The user taps the newest alert, and what it links to opens.
fn tap_alert(world: &mut World) -> Outcome {
    flush(world)?;
    let system = system(world);
    let count = system.alerts_shown.borrow().len();
    expect!(count > 0, "no alert to tap");
    if world.is_open() {
        remember_where(world);
    }
    let link = system.tap_alert(count - 1);
    if link.is_empty() {
        return Ok(());
    }
    if world.is_open() {
        foreground(world)?;
    }
    world.follow_link(&link)
}

/// The project `title` beside "shop", on the MC.
fn have_project(world: &mut World, title: &str) -> String {
    if !world.mc.projects.contains_key(title) {
        let row = json!({
            "id": title, "title": title, "workspaceRoot": format!("/work/{title}"), "scripts": [],
            "createdAt": "2026-09-01T09:00:00Z", "updatedAt": "2026-09-01T09:00:00Z",
        });
        world.mc.projects.insert(title.to_owned(), row.clone());
        world.mc.send_row_of(title, &row, "project");
    }
    title.to_owned()
}

/// Threads in these phases (title, phase, project) on the MC, which
/// pushes their activity to a phone in the background.
fn cover(world: &mut World, threads: &[(&str, &str, &str)]) -> Outcome {
    live_activity_on(world)?;
    push_of(world).keep_foreground = false;
    background(world)?;
    let system = system(world);
    for (title, phase, project) in threads {
        let thread = have_thread(world, title);
        if *project != "shop" {
            let project = have_project(world, project);
            update_row(&mut world.mc, &thread, json!({"projectId": project}));
        }
        set_phase(world, &thread, phase);
        // Newer first: each a moment after the last.
        system.tick(1000);
    }
    push_to_phone(world, json!({}))?;
    flush(world)
}

fn several(count: usize, phase: &'static str) -> Vec<(String, &'static str)> {
    (1..=count).map(|i| (format!("Agent {i}"), phase)).collect()
}

fn cover_several(world: &mut World, count: usize, phase: &'static str) -> Outcome {
    let threads = several(count, phase);
    let threads: Vec<(&str, &str, &str)> = threads
        .iter()
        .map(|(title, phase)| (title.as_str(), *phase, "shop"))
        .collect();
    cover(world, &threads)
}

fn ongoing(card: &Json) -> bool {
    card["ongoing"].as_bool() == Some(true)
}

fn done(card: &Json) -> bool {
    !ongoing(card) && text(&card["text"]).starts_with("Done")
}

fn no_card(world: &mut World) -> Outcome {
    flush(world)?;
    let card = system(world).card();
    expect!(
        card.is_none(),
        "the lock screen shows {}",
        card.map(|c| show(&c)).unwrap_or_default()
    );
    Ok(())
}

fn mute(world: &mut World, title: &str, muted: bool) -> Outcome {
    turn_on(world)?;
    push_of(world).keep_foreground = false;
    let thread = have_thread(world, title);
    if shown_thread(world) != title {
        go_home(world)?;
        open_thread(world, title)?;
    }
    world.touch(if muted { "muteAlerts" } else { "unmuteAlerts" })?;
    let key = format!("{}:{thread}", world.mc.environment_id);
    world.wait_until(
        |world| {
            registration_of(world)["mutedThreads"]
                .as_array()
                .is_some_and(|keys| keys.contains(&json!(key)))
                == muted
        },
        |world| {
            format!(
                "the MC to have {key} {}; it has {}",
                if muted { "muted" } else { "unmuted" },
                show(&registration_of(world))
            )
        },
    )?;
    world.wait_until(
        |world| {
            world
                .find(if muted { "unmuteAlerts" } else { "muteAlerts" })
                .is_some()
        },
        |world| format!("the way back; the screen says: {}", screen_texts(world)),
    )
}

fn quiet_hours(world: &mut World, start: &str, end: &str, approvals: bool) -> Outcome {
    turn_on(world)?;
    open_notification_settings(world)?;
    world.touch("notificationsQuietStart")?;
    world.type_text(start)?;
    world.touch("notificationsQuietEnd")?;
    world.type_text(end)?;
    if approvals {
        world.touch("notificationsQuietAllowApprovals")?;
    }
    world.touch("notificationsQuietSave")?;
    let (from, to) = (minutes_of(start)?, minutes_of(end)?);
    world.wait_until(
        |world| {
            let hours = &registration_of(world)["quietHours"];
            hours["start"].as_i64() == Some(from)
                && hours["end"].as_i64() == Some(to)
                && hours["allowApprovals"].as_bool().unwrap_or(false) == approvals
        },
        |world| {
            format!(
                "the MC to have quiet hours; it has {}",
                show(&registration_of(world))
            )
        },
    )?;
    let said = text_of(world, "notificationsQuietHoursState");
    expect!(
        said == format!("Alerts wait from {start} to {end}."),
        "the screen says: {}",
        screen_texts(world)
    );
    Ok(())
}

fn the_mc(world: &World, label: &str) -> Outcome {
    expect!(
        label == world.mc.label,
        "the phone is paired with {}",
        world.mc.label
    );
    Ok(())
}

type Run = fn(&mut World, &Captures, &Table) -> Outcome;

fn step(steps: &mut Steps, pattern: &str, run: Run) {
    steps.surface_step(pattern, run);
}

pub fn register(steps: &mut Steps) {
    steps.extension(pushes);

    // Settings → Notifications.

    step(
        steps,
        "the user turns on device notifications",
        |world, _, _| {
            open_notification_settings(world)?;
            expect!(
                !checked(world, "notificationsDevice")?,
                "device notifications are already on"
            );
            world.touch("notificationsDevice")
        },
    );

    step(
        steps,
        "the user (allows|refuses) notifications when the phone asks",
        |world, c, _| {
            let system = system(world);
            let asking = system.clone();
            world.wait_until(
                move |_| asking.asking(),
                |_| "the system to ask for notification permission".into(),
            )?;
            system.answer(c[0] == "allows");
            world.pump()
        },
    );

    // The scanner's, or Settings → Notifications'.
    step(
        steps,
        "the user is offered to open the system settings",
        |world, _, _| {
            if world.find("notificationsSettings").is_some() {
                let system = system(world);
                let before = system.settings_opened.get();
                world.touch("notificationsOpenSettings")?;
                return world.wait_until(
                    move |_| system.settings_opened.get() > before,
                    |_| "the system's notification settings for the app".into(),
                );
            }
            crate::phone::scan::offered_settings(world)
        },
    );

    step(
        steps,
        "the user is told notifications are (enabled|disabled)",
        |world, c, _| {
            let expected = format!("Notifications are {}.", c[0]);
            world.wait_until(
                |world| text_of(world, "notificationsStatus") == expected,
                |world| format!("{expected}; the screen says: {}", screen_texts(world)),
            )?;
            if c[0] == "enabled" {
                world.wait_until(has_registration, |_| {
                    "the phone to register with the MC".into()
                })?;
                expect!(
                    checked(world, "notificationsDevice")?,
                    "the switch shows notifications off"
                );
            } else {
                expect!(!has_registration(world), "the phone registered with the MC");
            }
            Ok(())
        },
    );

    step(steps, "device notifications are on", |world, _, _| {
        turn_on(world)
    });

    step(
        steps,
        "the user turns off device notifications",
        |world, _, _| {
            open_notification_settings(world)?;
            expect!(
                checked(world, "notificationsDevice")?,
                "device notifications are off"
            );
            world.touch("notificationsDevice")
        },
    );

    step(
        steps,
        "the phone's notification settings for HAL-C2 open",
        |world, _, _| {
            let system = system(world);
            world.wait_until(
                move |_| system.settings_opened.get() > 0,
                |_| "the system's notification settings to open".into(),
            )?;
            // Android owns the way back: the switch stays as the system has it.
            expect!(
                checked(world, "notificationsDevice")?,
                "the switch turned off with the system still allowing"
            );
            Ok(())
        },
    );

    step(
        steps,
        "the installed app build cannot receive notifications",
        |world, _, _| {
            system(world).installed.set(false);
            restart(world)
        },
    );

    step(
        steps,
        "the user opens notification settings",
        |world, _, _| open_notification_settings(world),
    );

    step(
        steps,
        "the user is told to install a newer app build",
        |world, _, _| {
            expect!(
                text_of(world, "notificationsUnsupported").contains("Install a newer build"),
                "the screen says: {}",
                screen_texts(world)
            );
            expect!(
                world.find("notificationsDevice").is_none(),
                "the screen still offers to turn notifications on"
            );
            Ok(())
        },
    );

    // The user blocks HAL-C2 in the system settings and comes back to the
    // app, which reads it again.
    step(
        steps,
        "the system blocks HAL-C2 notifications",
        |world, _, _| {
            system(world).granted.set(Permission::Denied);
            if !world.is_open() {
                return Ok(());
            }
            background(world)?;
            foreground(world)
        },
    );

    // Blocked while the app is away, which has not seen it yet.
    step(
        steps,
        "the system has blocked notifications for HAL-C2",
        |world, _, _| {
            system(world).granted.set(Permission::Denied);
            Ok(())
        },
    );

    step(
        steps,
        "the user allows HAL-C2 notifications in the system settings",
        |world, _, _| {
            flush(world)?;
            background(world)?;
            system(world).granted.set(Permission::Granted);
            Ok(())
        },
    );

    step(steps, "the user returns to the app", |world, _, _| {
        foreground(world)
    });

    step(
        steps,
        "notification settings show the phone as allowed",
        |world, _, _| {
            open_notification_settings(world)?;
            world.wait_until(
                |world| text_of(world, "notificationsPermission") == "System permission: Allowed",
                |world| {
                    format!(
                        "the permission to show as allowed; the screen says: {}",
                        screen_texts(world)
                    )
                },
            )
        },
    );

    // The distributor.

    step(
        steps,
        &format!("the user picked {Q} as the phone's UnifiedPush distributor"),
        |world, c, _| {
            let system = system(world);
            *system.installed_distributors.borrow_mut() = vec![
                ntfy(),
                Distributor {
                    id: "org.unifiedpush.distributor.nextpush".into(),
                    label: "NextPush".into(),
                },
            ];
            system.granted.set(Permission::Granted);
            open_notification_settings(world)?;
            world.touch("notificationsDevice")?;
            let id = system
                .installed_distributors
                .borrow()
                .iter()
                .find(|d| d.label == c[0])
                .map(|d| d.id.clone());
            let Some(id) = id else {
                fail!("{} is not installed", c[0]);
            };
            let name = format!("notificationsDistributor:{id}");
            world.wait_until(
                |world| world.find(&name).is_some(),
                |world| format!("{name}; the screen says: {}", screen_texts(world)),
            )?;
            world.touch(&name)?;
            world.wait_until(
                |world| registration_of(world)["distributor"] == id,
                |world| {
                    format!(
                        "the phone to register through {}; notifications are {}",
                        c[0],
                        show(&notifications(world))
                    )
                },
            )
        },
    );

    step(
        steps,
        &format!("{Q} sends the alert to the phone's endpoint at that distributor"),
        |world, c, _| {
            the_mc(world, &c[0])?;
            let subscribed = system(world).subscribed.borrow().clone();
            let fake = push_of(world);
            let Some(alerted) = fake
                .sent
                .iter()
                .find(|one| one.message.get("alert").is_some())
            else {
                fail!("the MC pushed no alert");
            };
            expect!(
                alerted.endpoint == FakePushSystem::endpoint_of(&subscribed)
                    && subscribed == "io.heckel.ntfy",
                "the alert went to {}, and the phone is registered with {subscribed}",
                alerted.endpoint
            );
            Ok(())
        },
    );

    step(
        steps,
        "no HAL-C2-hosted service carries the alert",
        |world, _, _| {
            for one in &push_of(world).sent {
                let host = url::Url::parse(&one.endpoint)
                    .ok()
                    .and_then(|u| u.host_str().map(str::to_owned))
                    .unwrap_or_default();
                expect!(host == "ntfy.sh", "a push went to {}", one.endpoint);
            }
            Ok(())
        },
    );

    step(
        steps,
        &format!("{Q} has several threads whose turns finished days ago"),
        |world, c, _| {
            the_mc(world, &c[0])?;
            for title in ["Old work 1", "Old work 2", "Old work 3"] {
                let thread = have_thread(world, title);
                update_row(
                    &mut world.mc,
                    &thread,
                    json!({
                        "latestRunId": format!("run-old-{thread}"), "status": "completed",
                        "latestRunCompletedAt": "2026-09-19T10:00:00Z",
                        "updatedAt": "2026-09-19T10:00:00Z",
                    }),
                );
            }
            Ok(())
        },
    );

    // The MC's process comes back: the phone connects again and registers
    // anew.
    step(steps, "the MC starts", |world, _, _| {
        let before = push_of(world).registrations;
        world.mc.drop_connection();
        world.wait_until(
            |world| {
                world
                    .mc
                    .peek::<FakePush>()
                    .is_some_and(|f| f.registrations > before)
            },
            |_| "the phone to register with the restarted MC".into(),
        )
    });

    step(
        steps,
        "no alert is pushed for those threads",
        |world, _, _| {
            for one in &push_of(world).sent {
                expect!(
                    one.message.get("alert").is_none(),
                    "the MC pushed {}",
                    show(&one.message)
                );
            }
            expect_no_alert(world)?;
            let card = system(world).card();
            expect!(
                card.is_none(),
                "the lock screen shows {}",
                card.map(|c| show(&c)).unwrap_or_default()
            );
            Ok(())
        },
    );

    // Agents' events.

    step(steps, "the app is in the background", |world, _, _| {
        push_of(world).keep_foreground = false;
        background(world)
    });

    step(steps, "the app is in the foreground", |world, _, _| {
        push_of(world).keep_foreground = true;
        if !world.is_open() {
            world.open()?;
        }
        foreground(world)
    });

    step(steps, "the app goes to the background", |world, _, _| {
        flush(world)?;
        push_of(world).keep_foreground = false;
        background(world)
    });

    step(steps, "the app (?:is|was) not running", |world, _, _| {
        turn_on(world)?;
        world.close()
    });

    step(
        steps,
        &format!(
            "an agent in {Q} (finishes its turn|fails|needs approval for a command|asks the user a question|needs the user's input)"
        ),
        |world, c, _| away_event(world, &c[0], &c[1]),
    );

    step(steps, "an agent finishes its turn", |world, _, _| {
        away_event(world, "Fix checkout", "finishes its turn")
    });

    step(
        steps,
        "agents in five threads finish their turns together",
        |world, _, _| {
            if !push_of(world).keep_foreground {
                background(world)?;
            }
            let mut due = Vec::new();
            for title in [
                "Fix checkout",
                "Add search",
                "Tidy docs",
                "Speed up tests",
                "Bump deps",
            ] {
                let thread = have_thread(world, title);
                set_phase(world, &thread, "completed");
                due.push(due_alert(world, &thread, "completed"));
            }
            alert(world, due)
        },
    );

    step(
        steps,
        &format!("the user is reading {Q} on the desktop"),
        |world, c, _| {
            let thread = have_thread(world, &c[0]);
            let at = iso(system(world).clock.get());
            update_row(&mut world.mc, &thread, json!({"lastVisitedAt": at}));
            Ok(())
        },
    );

    step(
        steps,
        "the alert reaches the phone more than ten minutes after that",
        |world, _, _| {
            system(world).tick(11 * MINUTE);
            flush(world)
        },
    );

    step(steps, "the same alert is delivered again", |world, _, _| {
        deliver_again(world)
    });

    // Alerts on the phone.

    step(
        steps,
        &format!("the first thread on {Q} finishes its turn"),
        |world, c, _| away_event(world, &format!("First on {}", c[0]), "finishes its turn"),
    );

    step(
        steps,
        &format!("the phone shows an alert for {Q}"),
        |world, c, _| {
            if !world.checking {
                if world.is_open() {
                    turn_on(world)?;
                    background(world)?;
                }
                let thread = have_thread(world, &c[0]);
                agent_event(world, &thread, "finishes its turn")?;
            }
            expect_alert_for(world, &c[0])
        },
    );

    step(steps, "the phone shows an alert", |world, _, _| {
        expect!(
            !shown_alerts(world, None)?.is_empty(),
            "the phone shows no alert"
        );
        Ok(())
    });

    step(steps, "the phone shows no alert", |world, _, _| {
        expect_no_alert(world)
    });

    step(
        steps,
        &format!("the phone shows one alert for {Q}"),
        |world, c, _| {
            flush(world)?;
            let posted = system(world)
                .alerts_posted
                .borrow()
                .iter()
                .filter(|one| one.effect["title"] == c[0])
                .count();
            expect!(posted == 1, "the phone put up {posted} alerts for {}", c[0]);
            Ok(())
        },
    );

    step(
        steps,
        &format!("the phone shows one alert titled {Q}"),
        |world, c, _| {
            let shown = shown_alerts(world, None)?;
            expect!(
                shown.len() == 1 && shown[0]["title"] == c[0],
                "the phone shows {}",
                describe_alerts(world)
            );
            Ok(())
        },
    );

    step(
        steps,
        "the alert lists the title of each of the five threads",
        |world, _, _| {
            let shown = shown_alerts(world, None)?;
            let body = shown.first().map(|a| text(&a["body"])).unwrap_or_default();
            let lines: Vec<&str> = body.split('\n').collect();
            for title in [
                "Fix checkout",
                "Add search",
                "Tidy docs",
                "Speed up tests",
                "Bump deps",
            ] {
                expect!(lines.contains(&title), "the alert reads {body}");
            }
            Ok(())
        },
    );

    step(
        steps,
        "a repeat delivery of that alert does not change it",
        |world, _, _| {
            let system = system(world);
            let before = system.alerts_posted.borrow().len();
            let shown = shown_alerts(world, None)?;
            deliver_again(world)?;
            flush(world)?;
            let after = shown_alerts(world, None)?;
            expect!(
                system.alerts_posted.borrow().len() == before && after == shown,
                "the phone now shows {}",
                describe_alerts(world)
            );
            Ok(())
        },
    );

    step(steps, "the user taps the alert", |world, _, _| {
        tap_alert(world)
    });

    step(steps, &format!("{Q} is shown once"), |world, c, _| {
        world.wait_until(
            |world| shown_thread(world) == c[0],
            |world| format!("{}; the screen says: {}", c[0], screen_texts(world)),
        )?;
        // Whatever was still on its way (the link the app started with,
        // the rows) has come.
        world.sync()?;
        world.pump()?;
        let shown = shown_thread(world);
        expect!(shown == c[0], "the app moved on to {shown}");
        Ok(())
    });

    step(
        steps,
        &format!("going back does not show {Q} again"),
        |world, c, _| {
            world.back()?;
            world.wait_until(
                |world| world.find("threadScreen").is_none() && world.find("homeScreen").is_some(),
                |world| {
                    format!(
                        "the home screen; the screen shows {} and says: {}",
                        shown_thread(world),
                        screen_texts(world)
                    )
                },
            )?;
            expect!(shown_thread(world) != c[0], "{} is shown again", c[0]);
            Ok(())
        },
    );

    // Alerts whose links name no thread.
    step(
        steps,
        "the phone shows an alert whose link (points outside HAL-C2|is malformed|names neither an environment nor a thread)",
        |world, c, _| {
            turn_on(world)?;
            remember_where(world);
            background(world)?;
            let link = match c[0].as_str() {
                "points outside HAL-C2" => "https://example.com/threads/env-a/tax-line",
                "is malformed" => "hal-c2://threads/%%zz/tax line?",
                _ => "hal-c2://threads",
            };
            push_to_phone(
                world,
                json!({"alert": {
                    "id": format!("odd:{}", c[0]), "kind": "completed", "title": "Tax line",
                    "body": "Agent finished", "link": link,
                }}),
            )?;
            expect!(
                !shown_alerts(world, None)?.is_empty(),
                "the alert did not reach the phone"
            );
            Ok(())
        },
    );

    step(steps, "the app stays where it was", |world, _, _| {
        foreground(world)?;
        world.sync()?;
        let (route, thread) = (world.state("route"), shown_thread(world));
        let fake = push_of(world);
        expect!(
            route["kind"] == fake.route_before["kind"] && thread == fake.thread_before,
            "the app went from {} to {}",
            show(&fake.route_before),
            show(&route)
        );
        Ok(())
    });

    step(steps, "no error is shown", |world, _, _| {
        let toasts = world.state("toasts")["toasts"].clone();
        expect!(
            toasts.as_array().is_none_or(Vec::is_empty),
            "the app shows {}",
            show(&toasts)
        );
        Ok(())
    });

    step(
        steps,
        &format!("the phone shows an alert for {Q} whose link is not a thread link"),
        |world, c, _| {
            turn_on(world)?;
            background(world)?;
            let thread = have_thread(world, &c[0]);
            push_of(world).draft = json!({
                "id": format!("odd:{thread}"), "kind": "completed", "title": c[0],
                "body": "Agent finished", "link": format!("https://example.com/{thread}"),
            });
            Ok(())
        },
    );

    step(
        steps,
        "the alert names the environment and the thread",
        |world, _, _| {
            let environment = world.mc.environment_id.clone();
            let mut draft = std::mem::take(&mut push_of(world).draft);
            let thread = text(&draft["id"]).chars().skip(4).collect::<String>();
            draft["environmentId"] = json!(environment);
            draft["threadId"] = json!(thread);
            let title = text(&draft["title"]);
            push_to_phone(world, json!({"alert": draft}))?;
            expect_alert_for(world, &title)
        },
    );

    // Force-stopped.

    step(
        steps,
        "the user force-stopped the app on Android",
        |world, _, _| {
            turn_on(world)?;
            world.close()?;
            system(world).force_stop();
            Ok(())
        },
    );

    step(steps, "later alerts arrive again", |world, _, _| {
        let system = system(world);
        world.wait_until(
            move |_| !system.subscribed.borrow().is_empty(),
            |_| "the app to ask its distributor for an endpoint again".into(),
        )?;
        world.sync()?;
        background(world)?;
        let thread = have_thread(world, "Add search");
        agent_event(world, &thread, "finishes its turn")?;
        expect_alert_for(world, "Add search")
    });

    // Live activity.

    step(steps, "live activity updates are on", |world, _, _| {
        live_activity_on(world)
    });

    step(
        steps,
        &format!("the user sends a message in {Q}"),
        |world, c, _| send_message(world, &c[0]),
    );

    step(
        steps,
        "the lock screen shows that agent work is in progress",
        |world, _, _| await_card(world, ongoing, "a card for work in progress").map(drop),
    );

    step(
        steps,
        &format!("the lock screen shows (?:that )?agent work (?:is )?in progress for {Q}"),
        |world, c, _| {
            if !world.checking {
                live_activity_on(world)?;
                send_message(world, &c[0])?;
            }
            let title = c[0].clone();
            await_card(
                world,
                move |card| ongoing(card) && mentions(card, &title),
                &format!("a card for {} at work", c[0]),
            )
            .map(drop)
        },
    );

    // The agent the user follows: the app keeps the state it is in.
    step(steps, "the agent finishes its turn", |world, _, _| {
        let current = push_of(world).current.clone();
        expect!(!current.is_empty(), "no agent is at work");
        agent_event(world, &current, "finishes its turn")
    });

    step(
        steps,
        "the lock screen (?:still )?shows that the agent work completed",
        |world, _, _| {
            let card = await_card(world, done, "a card for finished work")?;
            for key in ["chip", "action", "dismissAction"] {
                expect!(
                    card.get(key).is_none(),
                    "the finished card still has the {key} {}",
                    show(&card[key])
                );
            }
            Ok(())
        },
    );

    step(
        steps,
        "the result stays visible for up to 15 minutes",
        |world, _, _| {
            let timeout = current_card(world)?["timeoutMs"].as_f64().unwrap_or(0.0) as i64;
            expect!(
                timeout > 0 && timeout <= 15 * MINUTE,
                "the card stays for {timeout} ms"
            );
            let system = system(world);
            system.tick(14 * MINUTE);
            expect!(system.card().is_some(), "the card went before 15 minutes");
            system.tick(MINUTE + 1);
            expect!(
                system.card().is_none(),
                "the card is still there after 15 minutes"
            );
            Ok(())
        },
    );

    step(
        steps,
        "the lock screen shows a single card covering both threads",
        |world, _, _| {
            let card = await_card(
                world,
                |card| card["lines"].as_array().is_some_and(|l| l.len() == 2),
                "one card for two threads",
            )?;
            expect!(
                mentions(&card, "Fix checkout") && mentions(&card, "Add search"),
                "the card reads {}",
                show(&card)
            );
            for posted in system(world).cards_posted.borrow().iter() {
                expect!(
                    posted.effect["id"].as_i64() == Some(push_inbox::CARD_ID),
                    "a second card was posted: {}",
                    show(&posted.effect)
                );
            }
            Ok(())
        },
    );

    step(
        steps,
        "the user turns live activity updates (on|off)",
        |world, c, _| {
            open_notification_settings(world)?;
            expect!(
                checked(world, "notificationsLiveActivity")? != (c[0] == "on"),
                "live activity updates are already {}",
                c[0]
            );
            world.touch("notificationsLiveActivity")?;
            world.sync()
        },
    );

    step(
        steps,
        "sending work starts (no|a) live activity",
        |world, c, _| {
            let fake = push_of(world);
            fake.sent_work += 1;
            let title = format!("Sent work {}", fake.sent_work);
            send_message(world, &title)?;
            if c[0] == "a" {
                await_card(world, ongoing, "a card for work in progress").map(drop)
            } else {
                no_card(world)
            }
        },
    );

    step(steps, "live activity updates stay off", |world, _, _| {
        world.sync()?;
        expect!(
            notifications(world)["liveActivity"].as_bool() != Some(true)
                && !checked(world, "notificationsLiveActivity")?,
            "live activity updates are {}",
            show(&notifications(world))
        );
        Ok(())
    });

    step(
        steps,
        "the user is told notification permission is needed",
        |world, _, _| {
            world.wait_until(
                |world| {
                    text_of(world, "notificationsMessage").contains("needs notification permission")
                },
                |world| format!("the screen says: {}", screen_texts(world)),
            )
        },
    );

    // The phone in the user's hand.

    step(
        steps,
        "the user is on an Android (?:(\\d+) )?phone",
        |world, c, _| {
            // The group is optional: an Android phone of the version HAL-C2
            // targets.
            let sdk = c
                .first()
                .and_then(|v| v.parse::<i32>().ok())
                .map_or(35, |version| version + 20);
            let system = system(world);
            if system.android_sdk.get() != sdk {
                system.android_sdk.set(sdk);
                restart(world)?;
            }
            turn_on(world)
        },
    );

    step(
        steps,
        "the agent activity is shown as a live update",
        |world, _, _| {
            let card = await_card(world, ongoing, "a card")?;
            expect!(
                card["promoted"].as_bool() == Some(true) && !text(&card["chip"]).is_empty(),
                "the card is {}",
                show(&card)
            );
            Ok(())
        },
    );

    step(
        steps,
        "the agent activity is shown as an ongoing notification",
        |world, _, _| {
            let card = await_card(world, ongoing, "a card")?;
            expect!(
                card["promoted"].as_bool() != Some(true),
                "the card asks to be a live update: {}",
                show(&card)
            );
            Ok(())
        },
    );

    step(
        steps,
        "the user is offered the live update settings",
        |world, _, _| {
            open_notification_settings(world)?;
            world.touch("notificationsLiveUpdateSettings")?;
            let system = system(world);
            world.wait_until(
                move |_| system.live_update_settings_opened.get() > 0,
                |_| "the live update settings to open".into(),
            )
        },
    );

    step(
        steps,
        "the user is not offered the live update settings",
        |world, _, _| {
            open_notification_settings(world)?;
            expect!(
                world.find("notificationsLiveUpdateSettings").is_none(),
                "the screen offers the live update settings"
            );
            Ok(())
        },
    );

    step(
        steps,
        "the ongoing agent activity card is showing",
        |world, _, _| {
            live_activity_on(world)?;
            flush(world)?;
            if system(world).card().is_none() {
                send_message(world, "Fix checkout")?;
            }
            await_card(world, ongoing, "the activity card").map(drop)
        },
    );

    step(steps, "the user dismisses the card", |world, _, _| {
        flush(world)?;
        system(world).dismiss_card();
        Ok(())
    });

    step(steps, "the card is gone", |world, _, _| {
        sync(world)?;
        expect!(system(world).card().is_none(), "the card is still there");
        Ok(())
    });

    step(
        steps,
        "alerts still arrive when an agent finishes",
        |world, _, _| {
            background(world)?;
            let current = push_of(world).current.clone();
            agent_event(world, &current, "finishes its turn")?;
            expect_alert_for(world, "Fix checkout")?;
            expect!(
                system(world).card().is_none(),
                "the dismissed card came back"
            );
            Ok(())
        },
    );

    step(
        steps,
        "the lock screen shows work in progress for a turn that already ended",
        |world, _, _| {
            live_activity_on(world)?;
            send_message(world, "Fix checkout")?;
            await_card(world, ongoing, "a card for work in progress")?;
            // The turn ends while the app is away, and the push that said
            // so was lost.
            background(world)?;
            let thread = push_of(world).current.clone();
            set_phase(world, &thread, "completed");
            world.sync()?;
            system(world).in_flight.borrow_mut().clear();
            expect!(
                ongoing(&current_card(world)?),
                "the card already shows the turn ended"
            );
            Ok(())
        },
    );

    step(
        steps,
        "the lock screen shows the current state of the agent work",
        |world, _, _| await_card(world, done, "a card for the finished turn").map(drop),
    );

    step(
        steps,
        "no agent is working in any environment",
        |world, _, _| {
            for (id, row) in &world.mc.threads {
                expect!(row["activeRunId"].is_null(), "{id} is at work");
            }
            Ok(())
        },
    );

    step(
        steps,
        "the lock screen shows no agent activity",
        |world, _, _| {
            flush(world)?;
            let system = system(world);
            let card = system.card();
            expect!(
                card.is_none() && system.cards_posted.borrow().is_empty(),
                "the lock screen shows {}",
                card.map_or("a card it took down".into(), |c| show(&c))
            );
            Ok(())
        },
    );

    step(
        steps,
        &format!("an agent in {Q} was started from the desktop and is working"),
        |world, c, _| {
            background(world)?;
            let thread = have_thread(world, &c[0]);
            push_of(world).current = thread.clone();
            set_phase(world, &thread, "running");
            world.sync()?;
            system(world).in_flight.borrow_mut().clear();
            Ok(())
        },
    );

    step(
        steps,
        "two hours pass without a new update",
        |world, _, _| {
            flush(world)?;
            system(world).tick(120 * MINUTE + 1);
            Ok(())
        },
    );

    step(
        steps,
        &format!("{Q} no longer pushes to the phone"),
        |world, c, _| {
            let fake = push_of(world);
            expect!(
                !registered(fake) && fake.unregistrations > 0,
                "{} still has the phone registered: {}",
                c[0],
                show(&fake.registration)
            );
            Ok(())
        },
    );

    // An MC that did not hear the phone go pushes as it did before.
    step(
        steps,
        &format!("{Q} pushes an alert to the phone as it was registered"),
        |world, _, _| {
            let environment = world.mc.environment_id.clone();
            let system = system(world);
            let last = push_of(world).last_registration.clone();
            expect!(
                last.as_object().is_some_and(|o| !o.is_empty()),
                "the phone never registered"
            );
            let message = json!({
                "v": 1, "sentAt": system.clock.get() as f64,
                "alert": {
                    "id": "env:late:completed:run-9", "kind": "completed", "title": "Fix checkout",
                    "body": "Agent finished", "environmentId": environment, "threadId": "late",
                },
            });
            let body = hal_c2_mobile::push_crypto::encrypt(
                message.to_string().as_bytes(),
                &from_base64_url(&last["keys"]["p256dh"]),
                &from_base64_url(&last["keys"]["auth"]),
            );
            system
                .in_flight
                .borrow_mut()
                .push((text(&last["endpoint"]), body));
            system.deliver();
            Ok(())
        },
    );

    step(steps, "the lock screen activity ends", |world, _, _| {
        let card = system(world).card();
        expect!(
            card.is_none(),
            "the lock screen shows {}",
            card.map(|c| show(&c)).unwrap_or_default()
        );
        Ok(())
    });

    step(
        steps,
        &format!("the lock screen shows that the agent work in {Q} completed"),
        |world, c, _| {
            live_activity_on(world)?;
            send_message(world, &c[0])?;
            let current = push_of(world).current.clone();
            agent_event(world, &current, "finishes its turn")?;
            await_card(world, |card| !ongoing(card), "a card for finished work").map(drop)
        },
    );

    step(
        steps,
        "an older update saying the work is still running arrives late",
        |world, _, _| {
            let clock = system(world).clock.get();
            let fake = push_of(world);
            let Some(mut running) = fake.phases.get(&fake.current).cloned() else {
                fail!("no agent is at work");
            };
            running.phase = "running".into();
            running.at = clock - MINUTE;
            let activity = push_inbox::activity(vec![running], clock - MINUTE);
            push_to_phone(
                world,
                json!({"sentAt": (clock - MINUTE) as f64, "activity": activity}),
            )?;
            flush(world)
        },
    );

    step(
        steps,
        &format!("the user dismissed the agent activity card for {Q}"),
        |world, c, _| {
            live_activity_on(world)?;
            send_message(world, &c[0])?;
            let current = push_of(world).current.clone();
            agent_event(world, &current, "finishes its turn")?;
            await_card(world, |card| !ongoing(card), "a card for finished work")?;
            system(world).dismiss_card();
            Ok(())
        },
    );

    step(
        steps,
        &format!("the agent starts a new turn in {Q}"),
        |world, c, _| {
            let thread = have_thread(world, &c[0]);
            push_of(world).current = thread.clone();
            system(world).tick(MINUTE);
            set_phase(world, &thread, "running");
            push_to_phone(world, json!({}))
        },
    );

    step(
        steps,
        "the ongoing agent activity card is shown again",
        |world, _, _| await_card(world, ongoing, "the card back for the new turn").map(drop),
    );

    step(
        steps,
        &format!("the finished update for {Q} is delivered again"),
        |world, c, _| {
            flush(world)?;
            // That exact push, the one saying the work finished: a later
            // update naming the thread is not it.
            let fake = push_of(world);
            let finished = fake.sent.iter().rev().find(|one| {
                let activity = one.message["activity"]
                    .as_object()
                    .cloned()
                    .unwrap_or_default();
                let card = push_inbox::card(&activity, 1, 35);
                mentions(&card, &c[0]) && done(&card)
            });
            let Some(finished) = finished else {
                fail!("the MC pushed no finished update for {}", c[0]);
            };
            let again = (finished.endpoint.clone(), finished.body.clone());
            system(world).in_flight.borrow_mut().push(again);
            Ok(())
        },
    );

    step(steps, "no agent activity card is shown", |world, _, _| {
        no_card(world)
    });

    step(steps, "the agent's status changes", |world, _, _| {
        flush(world)?;
        let cards = system(world).cards_posted.borrow().len();
        let fake = push_of(world);
        fake.draft = json!({"cards": cards});
        let current = fake.current.clone();
        agent_event(world, &current, "needs approval")
    });

    step(steps, "the card updates without a sound", |world, _, _| {
        let before = push_of(world).draft["cards"].as_u64().unwrap_or(0) as usize;
        let system = system(world);
        let posted = system.clone();
        let card = await_card(
            world,
            move |_| posted.cards_posted.borrow().len() > before,
            "the card to change",
        )?;
        let channel = system
            .channels
            .borrow()
            .iter()
            .find(|channel| channel["id"] == card["channel"])
            .cloned()
            .unwrap_or_default();
        expect!(
            card["silent"].as_bool() == Some(true) && channel["importance"] == "low",
            "the card {} on the channel {}",
            show(&card),
            show(&channel)
        );
        Ok(())
    });

    step(
        steps,
        "alerts for finished agents still make a sound",
        |world, _, _| {
            background(world)?;
            let thread = have_thread(world, "Add search");
            agent_event(world, &thread, "finishes its turn")?;
            let shown = shown_alerts(world, Some("Add search"))?;
            let Some(first) = shown.first() else {
                fail!("no alert; the phone shows {}", describe_alerts(world));
            };
            let channel = system(world)
                .channels
                .borrow()
                .iter()
                .find(|channel| channel["id"] == first["channel"])
                .cloned();
            let Some(channel) = channel else {
                fail!(
                    "the alert's channel {} does not exist",
                    text(&first["channel"])
                );
            };
            expect!(
                channel["importance"] == "high",
                "alerts go to {}",
                show(&channel)
            );
            Ok(())
        },
    );

    step(
        steps,
        &format!("the agent in {Q} (is waiting for approval|is asking the user a question)"),
        |world, c, _| {
            live_activity_on(world)?;
            let thread = have_thread(world, &c[0]);
            push_of(world).current = thread.clone();
            let phase = if c[1] == "is waiting for approval" {
                "waiting_for_approval"
            } else {
                "waiting_for_input"
            };
            set_phase(world, &thread, phase);
            Ok(())
        },
    );

    step(steps, &format!("the card offers {Q}"), |world, c, _| {
        let action = c[0].clone();
        let card = await_card(
            world,
            move |card| card["action"] == action,
            &format!("the card to offer {}", c[0]),
        )?;
        expect!(!text(&card["link"]).is_empty(), "the card opens nothing");
        Ok(())
    });

    step(
        steps,
        &format!("the user taps {Q} on the card"),
        |world, c, _| {
            let card = current_card(world)?;
            expect!(
                card["action"] == c[0],
                "the card offers {}",
                text(&card["action"])
            );
            foreground(world)?;
            world.follow_link(&text(&card["link"]))
        },
    );

    // The card's text.

    step(
        steps,
        "the ongoing agent activity card covers (.+)",
        |world, c, _| {
            match c[0].as_str() {
                "one thread waiting for approval and others working" => cover(
                    world,
                    &[
                        ("Agent 1", "running", "shop"),
                        ("Agent 2", "running", "shop"),
                        ("Agent 3", "waiting_for_approval", "shop"),
                    ],
                ),
                "two threads waiting for approval or answers" => cover(
                    world,
                    &[
                        ("Agent 1", "waiting_for_approval", "shop"),
                        ("Agent 2", "waiting_for_input", "shop"),
                    ],
                ),
                "three threads working" => cover_several(world, 3, "running"),
                "two threads working and one failed" => cover(
                    world,
                    &[
                        ("Agent 1", "running", "shop"),
                        ("Agent 2", "running", "shop"),
                        ("Agent 3", "failed", "shop"),
                    ],
                ),
                "two threads finished and one failed" => cover(
                    world,
                    &[
                        ("Agent 1", "completed", "shop"),
                        ("Agent 2", "completed", "shop"),
                        ("Agent 3", "failed", "shop"),
                    ],
                ),
                "three threads finished" => cover_several(world, 3, "completed"),
                "two working threads in \"shop\"" => cover_several(world, 2, "running"),
                "only \"Fix checkout\" in \"shop\"" => {
                    cover(world, &[("Fix checkout", "running", "shop")])
                }
                // Newest first within a status: the approval came after the
                // question.
                "five threads in different states" => cover(
                    world,
                    &[
                        ("Add search", "waiting_for_input", "shop"),
                        ("Fix checkout", "waiting_for_approval", "shop"),
                        ("Write guide", "running", "docs"),
                        ("Speed up tests", "failed", "shop"),
                        ("Fix typos", "completed", "docs"),
                    ],
                ),
                what => fail!("no card covering {what}"),
            }
        },
    );

    step(steps, &format!("the card is titled {Q}"), |world, c, _| {
        let card = current_card(world)?;
        expect!(
            card["title"] == c[0],
            "the card is titled {}",
            text(&card["title"])
        );
        Ok(())
    });

    step(
        steps,
        &format!("the card says {Q} and that two are active"),
        |world, c, _| {
            let subtext = text(&current_card(world)?["subtext"]);
            expect!(
                subtext == format!("{} · 2 active", c[0]),
                "the card says {subtext}"
            );
            Ok(())
        },
    );

    step(
        steps,
        &format!("the card says {Q} beside its status"),
        |world, c, _| {
            let said = text(&current_card(world)?["text"]);
            expect!(
                said == format!("Working · {}", c[0]),
                "the card says {said}"
            );
            Ok(())
        },
    );

    step(steps, "the card shows no progress bar", |world, _, _| {
        let card = current_card(world)?;
        expect!(
            card.get("progress").is_none() && card.get("progressMax").is_none(),
            "the card is {}",
            show(&card)
        );
        Ok(())
    });

    // Android shows a card's lines when it is expanded, which the card has
    // already.
    step(steps, "the user expands the card", |world, _, _| {
        current_card(world).map(drop)
    });

    step(
        steps,
        "each thread is listed on its own line with its status before its title",
        |world, _, _| {
            let card = current_card(world)?;
            let lines: Vec<String> = card["lines"]
                .as_array()
                .map(|l| l.iter().map(text).collect())
                .unwrap_or_default();
            let expected = [
                ("Approval", "Fix checkout"),
                ("Input", "Add search"),
                ("Failed", "Speed up tests"),
                ("Working", "Write guide"),
                ("Done", "Fix typos"),
            ];
            expect!(lines.len() == expected.len(), "the card lists {lines:?}");
            for (index, (status, title)) in expected.iter().enumerate() {
                expect!(
                    lines[index].starts_with(&format!("{status} {title}")),
                    "line {} reads {}",
                    index + 1,
                    lines[index]
                );
            }
            Ok(())
        },
    );

    step(
        steps,
        "a thread's project is named when the threads are from different projects",
        |world, _, _| {
            let card = current_card(world)?;
            let lines: Vec<String> = card["lines"]
                .as_array()
                .map(|l| l.iter().map(text).collect())
                .unwrap_or_default();
            expect!(
                lines.len() > 3 && lines[0].ends_with(" · shop") && lines[3].ends_with(" · docs"),
                "the card lists {lines:?}"
            );
            Ok(())
        },
    );

    step(
        steps,
        "a thread is renamed while its approval is waiting",
        |world, _, _| {
            let thread = push_of(world).current.clone();
            set_phase(world, &thread, "waiting_for_approval");
            let system = system(world);
            system.tick(5 * MINUTE);
            update_row(
                &mut world.mc,
                &thread,
                json!({"title": "Fix the checkout total", "updatedAt": iso(system.clock.get())}),
            );
            await_card(
                world,
                |card| mentions(card, "Fix the checkout total"),
                "the card to show the new title",
            )
            .map(drop)
        },
    );

    step(
        steps,
        "the card shows no time and no running timer",
        |world, _, _| {
            let card = current_card(world)?;
            expect!(
                card["showWhen"].as_bool() != Some(true)
                    && card.get("chronometer").is_none()
                    && card.get("when").is_none(),
                "the card is {}",
                show(&card)
            );
            Ok(())
        },
    );

    step(
        steps,
        "the live update covers (.+)",
        |world, c, _| match c[0].as_str() {
            "one agent working" => cover_several(world, 1, "running"),
            "an agent waiting for approval" => cover_several(world, 1, "waiting_for_approval"),
            "an agent asking a question" => cover_several(world, 1, "waiting_for_input"),
            "an agent waiting for an update" => cover_several(world, 1, "stale"),
            "two agents working" => cover_several(world, 2, "running"),
            "ten agents working" => cover_several(world, 10, "running"),
            what => fail!("no live update covering {what}"),
        },
    );

    step(
        steps,
        &format!("the live update chip reads {Q}"),
        |world, c, _| {
            let card = current_card(world)?;
            expect!(
                card["promoted"].as_bool() == Some(true) && card["chip"] == c[0],
                "the card is {}",
                show(&card)
            );
            Ok(())
        },
    );

    step(
        steps,
        "the ongoing agent activity card shows that the agent work completed",
        |world, _, _| {
            live_activity_on(world)?;
            send_message(world, "Fix checkout")?;
            let current = push_of(world).current.clone();
            agent_event(world, &current, "finishes its turn")?;
            await_card(world, |card| !ongoing(card), "a card for finished work")?;
            go_home(world)
        },
    );

    step(steps, "the card can be swiped away", |world, _, _| {
        expect!(!ongoing(&current_card(world)?), "the card is pinned");
        Ok(())
    });

    step(
        steps,
        &format!("tapping the card opens {Q}"),
        |world, c, _| {
            let link = text(&current_card(world)?["link"]);
            world.follow_link(&link)?;
            world.wait_until(
                |world| shown_thread(world) == c[0],
                |world| format!("{}; the screen says: {}", c[0], screen_texts(world)),
            )
        },
    );

    step(steps, "the card offers no buttons", |world, _, _| {
        let card = current_card(world)?;
        expect!(
            text(&card["action"]).is_empty() && text(&card["dismissAction"]).is_empty(),
            "the card is {}",
            show(&card)
        );
        Ok(())
    });

    step(
        steps,
        "the card shows no live update chip",
        |world, _, _| {
            let card = current_card(world)?;
            expect!(
                text(&card["chip"]).is_empty() && card["promoted"].as_bool() != Some(true),
                "the card is {}",
                show(&card)
            );
            Ok(())
        },
    );

    // The system's own settings.

    step(
        steps,
        "the user opens the notification settings of HAL-C2 in the system settings",
        |world, _, _| {
            open_notification_settings(world)?;
            world.touch("notificationsOpenSettings")?;
            let system = system(world);
            world.wait_until(
                move |_| system.settings_opened.get() > 0,
                |_| "the system settings to open".into(),
            )
        },
    );

    step(
        steps,
        &format!("{Q} and {Q} are listed as separate categories"),
        |world, c, _| {
            let system = system(world);
            let channels = system.channels.borrow();
            let id = |name: &str| {
                channels
                    .iter()
                    .find(|channel| channel["name"] == name)
                    .map(|channel| text(&channel["id"]))
            };
            let (first, second) = (id(&c[0]), id(&c[1]));
            expect!(
                first.is_some() && second.is_some() && first != second,
                "the system lists {}",
                show(&Json::Array(channels.clone()))
            );
            Ok(())
        },
    );

    step(
        steps,
        "the phone hides sensitive notification content on the lock screen",
        |world, _, _| {
            system(world).hide_sensitive.set(true);
            // The activity card is on the lock screen too, so it is on here.
            live_activity_on(world)
        },
    );

    step(
        steps,
        "the lock screen does not show the thread's title or text",
        |world, _, _| {
            let mut shown = shown_alerts(world, None)?;
            expect!(!shown.is_empty(), "no alert reached the phone");
            shown.push(await_card(
                world,
                |_| true,
                "the activity card on the lock screen",
            )?);
            for item in shown {
                // Each has the thread in it, so hiding it is what passes.
                expect!(
                    item.to_string().contains("Fix checkout"),
                    "nothing to hide in {}",
                    show(&item)
                );
                let lock_screen = system(world).on_lock_screen(&item);
                expect!(
                    !lock_screen.contains("Fix checkout")
                        && !lock_screen.contains("Agent finished"),
                    "the lock screen shows {lock_screen:?} of {}",
                    show(&item)
                );
            }
            Ok(())
        },
    );

    // Stale and future pushes.

    step(
        steps,
        "an update arrives that is dated an hour ahead",
        |world, _, _| {
            background(world)?;
            let thread = have_thread(world, "Add search");
            set_phase(world, &thread, "completed");
            let due = due_alert(world, &thread, "completed");
            let ahead = system(world).clock.get() + 60 * MINUTE;
            let activity =
                push_inbox::activity(push_of(world).phases.values().cloned().collect(), ahead);
            push_to_phone(
                world,
                json!({"sentAt": ahead as f64, "alert": due, "activity": activity}),
            )?;
            flush(world)
        },
    );

    step(steps, "the phone shows nothing for it", |world, _, _| {
        expect_no_alert(world)?;
        expect!(
            system(world).card().is_none(),
            "the lock screen shows a card"
        );
        Ok(())
    });

    step(
        steps,
        &format!("a current update arrives for {Q}"),
        |world, c, _| {
            let thread = have_thread(world, &c[0]);
            agent_event(world, &thread, "finishes its turn")
        },
    );

    step(steps, "the phone shows it", |world, _, _| {
        expect_alert_for(world, "Fix checkout")
    });

    // Mutes and quiet hours.

    step(
        steps,
        &format!("the user mutes alerts for {Q}"),
        |world, c, _| mute(world, &c[0], true),
    );
    step(
        steps,
        &format!("alerts for {Q} are muted"),
        |world, c, _| mute(world, &c[0], true),
    );
    step(steps, &format!("the user unmutes {Q}"), |world, c, _| {
        mute(world, &c[0], false)
    });

    step(
        steps,
        "the user set quiet hours from (\\d\\d:\\d\\d) to (\\d\\d:\\d\\d)",
        |world, c, _| quiet_hours(world, &c[0], &c[1], false),
    );

    step(
        steps,
        "the user set quiet hours that let approval requests through",
        |world, _, _| quiet_hours(world, "22:00", "07:00", true),
    );

    step(
        steps,
        "an agent finishes its turn at (\\d\\d:\\d\\d)",
        |world, c, _| {
            advance_to(world, &c[0])?;
            away_event(world, "Fix checkout", "finishes its turn")
        },
    );

    step(
        steps,
        "an agent needs approval during quiet hours",
        |world, _, _| {
            advance_to(world, "23:00")?;
            away_event(world, "Fix checkout", "needs approval for a command")
        },
    );

    step(
        steps,
        "the phone shows no alert until (\\d\\d:\\d\\d)",
        |world, c, _| {
            expect_no_alert(world)?;
            let until = minutes_of(&c[0])?;
            let before = (until - 1).rem_euclid(1440);
            advance_to(world, &format!("{:02}:{:02}", before / 60, before % 60))?;
            expect_no_alert(world)?;
            advance_to(world, &c[0])?;
            expect_alert_for(world, "Fix checkout")
        },
    );

    let _ = Duration::zero;
}
