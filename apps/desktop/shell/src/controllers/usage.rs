//! `usage`, desktop-qt's UsageController: the usage page, which the shell
//! owns (the route `usage`): token use and estimated cost from each
//! environment's session history, and how much of each provider's rate
//! limits is left. The prices that cost is estimated with are
//! [`usage_prices`](super::usage_prices)'.
//!
//! Usage: every chosen environment is asked for `server.getUsageSummary` over
//! the window, and the answers merge: the newest read owns a transcript
//! directory several environments share, an environment keeps only the
//! providers whose directories it owns, and one on another contract is left
//! out and named (an older server, or a newer one this app must be updated
//! for). The records the owning sources could not read are counted once, in
//! one notice. An environment still scanning does not hold back the
//! others. A plugin's source that other sources already count
//! (`countsInTotals: false`, such as CLIProxyAPI's) is shown beside the
//! totals and kept out of them, the models and the chart. The providers the
//! user hid, and those this app does not know and no plugin names, are taken
//! out before anything is added up.
//!
//! An environment none of whose figures for the window are held is first
//! asked for what it last saved (`provisional`), whose sources still being
//! read are marked as refreshing, and then for the exact figures. A window
//! chosen while another shows leaves that one on the page until the new one
//! has figures, or none are to come.
//!
//! Limits: no call of their own. While limits show, each chosen
//! environment's `config` shape brings its providers' `usageLimits`, and
//! `server.refreshProviders` asks for them afresh: on showing, at most every
//! five minutes per environment, or whenever the user refreshes. The same
//! shape's `config.usageLimitSources` brings the accounts of its hubs.
//! Accounts of one driver pool per window.
//!
//! Publishes `usage`: {open, metric: cost | tokens | limits, windowDays: 1 |
//! 7 | 30 | 90, windowLabel, environmentId ("" for all), environments [{id,
//! label, status: scanning | ready | failed | outdated | offline}], scanning,
//! refreshing, notices [text], message (why there is nothing to show, or ""),
//! detail (what will show there and when, or ""), shownDays (the window the
//! figures and windowLabel are of), waiting (that a window chosen since is
//! still being read, or ""), providers [{id, label, shown}] every provider
//! there is something of, the hidden ones too,
//! summary {costUsd, totalTokens, sessions, unpricedShare (of the tokens),
//! cacheSavingsUsd, cachedInputTokens, uncachedInputTokens,
//! cacheCreationTokens, outputTokens, costs (what the cost is made of, see
//! [`Spent::costs`]) | null, refreshing (a source of it is still being read),
//! providers [{id, label, costUsd, totalTokens, sessions, refreshing}] the
//! metric's biggest first, series [{id, label}] the same in the place each
//! always has, beside [{id,
//! label, costUsd, totalTokens, requests, accounts [{label, costUsd,
//! totalTokens, requests}] the metric's biggest first}] (not in the totals),
//! models [{provider, label, model, costUsd, totalTokens, unpriced, unpricedTokens,
//! refreshing}], periods [{key, label, costUsd, totalTokens, parts {costUsd
//! [one per series], totalTokens [one per series]}}] newest first, chart
//! [{key, label, heading, costUsd [one per series], totalTokens [one per
//! series]}] every period of the window, oldest first} | null, limits {pools
//! [{driver, label, windows [{key,
//! label, remainingPercent, resetsAt, accounts [{name, usedPercent,
//! resetsAt}]}], credits [{key, account, name, available, nextExpiresAt,
//! busy, waiting (another of the account's is being used, or its limits are yet
//! to be read since one was), status, and for one kind of reset of an account
//! that banks several, creditId, label, description (what it refills)}]}],
//! notices [text]} ({} unless limits show)}.
//!
//! And `usageModel`, by itself so that opening a model leaves the lists as
//! they are: {provider, model, costUsd, totalTokens, unpriced,
//! unpricedTokens, perMillionUsd | null, cacheHitRate | null, tokens [{label,
//! tokens, share}], reasoningTokens, costs, chart (of one series),
//! refreshing} of the model opened, or null.
//!
//! Actions: `usage.metric {metric}`, `usage.window {days}` and
//! `usage.provider {id}`, which hides a provider or shows it again (all kept
//! on this device), `usage.model {provider, model}`, which opens a model or
//! closes it, `usage.environment {id}`, `usage.refresh`, and
//! `usage.resetCredit {key, creditId?}`, which spends one of the row's banked
//! reset credits: for a kind, only while `creditId` is still the one it
//! offers. The palette's "usage.refresh" opens the page first. `usage.open`
//! is Navigation's.

use std::cmp::Ordering;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::rc::Rc;

use chrono::{
    DateTime, Duration, FixedOffset, Local, NaiveDate, SecondsFormat, TimeZone as _, Utc,
};
use ljos::prelude::Engine;
use serde_json::{Map, json};

use crate::bridge::Bridge;
use crate::commands::Commands;
use crate::controller::{self, Controller, Init, Me, Window};
use crate::controllers::navigation::{Navigation, Route, at_kind};
use crate::controllers::settings::Settings;
use crate::controllers::usage_costs::Spent;
use crate::controllers::usage_prices::{Environment, environments_of};
use crate::json::Json;
use crate::keybindings as keymap;
use crate::mc::{Mc, McError, SubId};
use crate::store;

const KEY: &str = "usage";
const MODEL_KEY: &str = "usageModel";
/// Where the metric and window are kept on this device.
const PREFERENCES: &str = "usage";
const METRICS: [&str; 3] = ["cost", "tokens", "limits"];
const WINDOWS: [i64; 4] = [1, 7, 30, 90];
/// Limits are asked for afresh at most this often, unless the user asks.
const LIMITS_THROTTLE_SECS: i64 = 5 * 60;
/// The contract versions whose summaries merge.
const CONTRACT_SINCE: i64 = 4;
const CONTRACT: i64 = 6;

/// The providers whose usage this app can name, in the place each has on the
/// chart and in the tables. A plugin's source brings its own name.
const USAGE_PROVIDERS: [(&str, &str); 9] = [
    ("codex", "Codex"),
    ("claude", "Claude Code"),
    ("grok", "Grok Build"),
    ("acpRegistry", "ACP Registry"),
    ("antigravity", "Antigravity"),
    ("cursor", "Cursor"),
    ("muse", "Muse Code"),
    ("opencode", "OpenCode"),
    ("pi", "Pi"),
];
const DRIVER_LABELS: [(&str, &str); 5] = [
    ("codex", "Codex"),
    ("claudeAgent", "Claude Code"),
    ("grok", "Grok Build"),
    ("cursor", "Cursor"),
    ("opencode", "OpenCode"),
];
const WINDOW_KINDS: [&str; 3] = ["session", "weekly", "monthly"];

fn driver_label(driver: &str) -> Option<&'static str> {
    DRIVER_LABELS
        .iter()
        .find(|(d, _)| *d == driver)
        .map(|(_, l)| *l)
}

/// The id usage counts a provider's driver under.
fn usage_provider(driver: &str) -> &str {
    if driver == "claudeAgent" {
        "claude"
    } else {
        driver
    }
}

/// What this app calls a provider of usage; its id when it has no name for it.
fn usage_name(id: &str) -> String {
    USAGE_PROVIDERS
        .iter()
        .find(|(known, _)| *known == id)
        .map_or(id, |(_, name)| *name)
        .to_owned()
}

/// `past 7 days`.
fn window_words(days: i64) -> String {
    if days == 1 {
        "past 24 hours".into()
    } else {
        format!("past {days} days")
    }
}

/// The zone the window's days and the labels of its hours are read in.
#[derive(Clone)]
pub struct Zone {
    id: String,
    offset: Rc<dyn Fn(DateTime<Utc>) -> FixedOffset>,
    /// The machine's: the platform names it.
    local: bool,
}

impl Zone {
    /// This machine's, as the MC is told its name (`timeZone`).
    pub fn system() -> Zone {
        Zone {
            id: iana_time_zone::get_timezone().unwrap_or_else(|_| "UTC".into()),
            offset: Rc::new(|at| Local.offset_from_utc_datetime(&at.naive_utc())),
            local: true,
        }
    }

    /// A zone named `id` that is `seconds` east of UTC all year.
    pub fn fixed(id: &str, seconds: i32) -> Zone {
        let offset = FixedOffset::east_opt(seconds).unwrap_or(FixedOffset::east_opt(0).unwrap());
        Zone {
            id: id.to_owned(),
            offset: Rc::new(move |_| offset),
            local: false,
        }
    }

    /// A zone whose offset changes: `offset` says what it is at an instant.
    pub fn changing(id: &str, offset: impl Fn(DateTime<Utc>) -> FixedOffset + 'static) -> Zone {
        Zone {
            id: id.to_owned(),
            offset: Rc::new(offset),
            local: false,
        }
    }

    /// QDateTime::timeZoneAbbreviation at `instant`: the machine's zone as
    /// the zone database names it ("PST", "PDT"), another by its offset.
    pub fn abbreviation(&self, instant: DateTime<Utc>) -> String {
        if self.local {
            let names = ljos::locale::Locale::named("en_US").zone_names(instant.timestamp_millis());
            return names.abbreviation;
        }
        self.at(instant).offset().to_string()
    }

    fn at(&self, instant: DateTime<Utc>) -> DateTime<FixedOffset> {
        instant.with_timezone(&(self.offset)(instant))
    }
}

type Clock = Rc<dyn Fn() -> DateTime<Utc>>;

fn text(object: &Json, field: &str) -> String {
    object
        .get(field)
        .and_then(Json::as_str)
        .unwrap_or_default()
        .to_owned()
}

fn number(object: &Json, field: &str) -> f64 {
    object.get(field).and_then(Json::as_f64).unwrap_or(0.0)
}

fn array(object: &Json, field: &str) -> Vec<Json> {
    object
        .get(field)
        .and_then(Json::as_array)
        .cloned()
        .unwrap_or_default()
}

/// The list under `field`, where it is.
fn list<'a>(object: &'a Json, field: &str) -> &'a [Json] {
    object
        .get(field)
        .and_then(Json::as_array)
        .map_or(&[], Vec::as_slice)
}

/// The object under `field`; null (which reads as empty) otherwise.
fn object(value: &Json, field: &str) -> Json {
    match value.get(field) {
        Some(o @ Json::Object(_)) => o.clone(),
        _ => Json::Null,
    }
}

fn empty(value: &Json) -> bool {
    value.as_object().is_none_or(Map::is_empty)
}

fn instant(text: &str) -> Option<DateTime<Utc>> {
    DateTime::parse_from_rfc3339(text)
        .ok()
        .map(|t| t.with_timezone(&Utc))
}

fn iso(at: DateTime<Utc>) -> String {
    at.to_rfc3339_opts(SecondsFormat::Millis, true)
}

fn day_of(text: &str) -> Option<NaiveDate> {
    NaiveDate::parse_from_str(text, "%Y-%m-%d").ok()
}

fn day_text(day: NaiveDate) -> String {
    day.format("%Y-%m-%d").to_string()
}

fn contract_of(summary: &Json) -> i64 {
    summary
        .get("contractVersion")
        .and_then(Json::as_i64)
        .unwrap_or(0)
}

fn compatible(summary: &Json) -> bool {
    (CONTRACT_SINCE..=CONTRACT).contains(&contract_of(summary))
}

fn fingerprint(source: &Json) -> String {
    let print = object(source, "fingerprint");
    [
        text(&print, "hostId"),
        text(&print, "provider"),
        text(&print, "resolvedHomePath"),
        text(&print, "volumeId"),
    ]
    .join(" ")
}

/// The one notice for the session records the merged sources skipped.
fn skipped_notice(records: f64) -> String {
    if records == 1.0 {
        "Skipped 1 session record that could not be read.".into()
    } else {
        format!("Skipped {records} session records that could not be read.")
    }
}

/// Whether some of a summary's figures are the last saved ones.
fn provisional(summary: &Json) -> bool {
    list(summary, "sources")
        .iter()
        .any(|source| source.get("refreshing") == Some(&Json::Bool(true)))
}

fn source_provider(source: &Json) -> String {
    text(source.get("fingerprint").unwrap_or(&Json::Null), "provider")
}

/// The place a provider has on the chart and in the tables, whatever ranks
/// the summaries: the agents in their order, then any plugin's source.
fn provider_place(id: &str) -> (usize, String) {
    let known = USAGE_PROVIDERS.iter().position(|(known, _)| *known == id);
    (known.unwrap_or(USAGE_PROVIDERS.len()), id.to_owned())
}

/// Each provider's cost and tokens of one period.
type Parts = HashMap<String, (f64, f64)>;

fn add_part(parts: &mut Parts, provider: &str, spent: &Spent) {
    let part = parts.entry(provider.to_owned()).or_default();
    part.0 += spent.cost;
    part.1 += spent.tokens;
}

/// The rows a chart draws: each period with `amounts` of its place, the cost
/// and tokens of every series.
fn chart(periods: &[Period], amounts: impl Fn(i64) -> (Vec<f64>, Vec<f64>)) -> Vec<Json> {
    (0..)
        .zip(periods)
        .map(|(place, period)| {
            let (cost, used) = amounts(place);
            json!({
                "key": period.key,
                "label": period.label,
                "heading": period.heading,
                "costUsd": cost,
                "totalTokens": used,
            })
        })
        .collect()
}

/// Which period of `window` a bucket falls in, counted from its first; -1 for
/// none.
fn place_of(bucket: &Json, window: &Json, hourly: bool) -> i64 {
    if hourly {
        let since = instant(&text(window, "sinceTime"));
        let hour = instant(&text(bucket, "hourStart"));
        return match (since, hour) {
            (Some(since), Some(hour)) if hour >= since => (hour - since).num_seconds() / (60 * 60),
            _ => -1,
        };
    }
    match (
        day_of(&text(window, "sinceDay")),
        day_of(&text(bucket, "day")),
    ) {
        (Some(since), Some(day)) if day >= since => (day - since).num_days(),
        _ => -1,
    }
}

/// `2 PM` in `zone`. An hour the clocks repeat when they fall back says its
/// zone too. The "%-I %p" pattern carries a literal ASCII space, so it
/// cannot gain the no-break space `sidebar_model::plain_spaces` removes.
fn hour_name(at: DateTime<Utc>, zone: &Zone) -> String {
    let local = zone.at(at);
    let name = local.format("%-I %p").to_string();
    for away in [-60 * 60, 60 * 60] {
        let other = zone.at(at + Duration::seconds(away));
        if other.date_naive() == local.date_naive()
            && other.format("%H").to_string() == local.format("%H").to_string()
        {
            return format!("{name} {}", zone.abbreviation(at));
        }
    }
    name
}

fn month_day(day: NaiveDate) -> String {
    day.format("%b %-d").to_string()
}

fn month_day_hour(at: DateTime<FixedOffset>) -> String {
    at.format("%b %-d, %-I %p").to_string()
}

fn kind_rank(kind: &str) -> usize {
    WINDOW_KINDS
        .iter()
        .position(|k| *k == kind)
        .unwrap_or(WINDOW_KINDS.len())
}

#[derive(Clone, Default)]
struct Answer {
    /// scanning, ready, failed, offline
    status: String,
    summary: Json,
    /// What the summary was asked over.
    window: Json,
}

/// One environment to read, and how.
struct Ask {
    generation: u64,
    environment: String,
    window: Json,
    /// The user asked for it: `refreshing` counts it.
    rescan: bool,
    /// Not for what the MC last saved.
    exact: bool,
}

/// Where an account's reset credit is spent: `provider.consumeResetCredit`'s
/// input.
#[derive(Clone, Default)]
struct Redeem {
    environment_id: String,
    input: Json,
}

/// One kind of reset an account banks, and where it is redeemed: always where
/// it was read.
#[derive(Clone)]
struct Kind {
    credit_id: String,
    label: String,
    description: String,
    available: i64,
    expires_at: String,
    redeem: Redeem,
}

/// The kinds of reset `credits` lists, in the MC's order. Empty when it lists
/// none that can be used, and the credits are then one total. `account` is
/// what names the account to `environment_id`.
fn kinds(credits: &Json, environment_id: &str, account: &Json) -> Vec<Kind> {
    array(credits, "options")
        .iter()
        .filter_map(|option| {
            let field = |name| Some(text(option, name).trim().to_owned()).filter(|t| !t.is_empty());
            let credit_id = field("creditId")?;
            let mut input = account.clone();
            input["creditId"] = json!(credit_id);
            Some(Kind {
                credit_id,
                label: field("label")?,
                description: field("description")?,
                available: option
                    .get("availableCount")
                    .and_then(Json::as_i64)
                    .filter(|n| *n > 0)?,
                expires_at: text(option, "expiresAt"),
                redeem: Redeem {
                    environment_id: environment_id.to_owned(),
                    input,
                },
            })
        })
        .collect()
}

/// A row of banked resets the page has shown since it opened.
struct Offer {
    key: String,
    /// The account it is of, and how that reads.
    account: String,
    name: String,
    /// The kind of reset and its credit; both empty for a total.
    label: String,
    credit_id: String,
    redeem: Redeem,
    /// Whether the page still offers it.
    live: bool,
    /// What came of using it last.
    status: String,
}

/// What stays on the page while a window chosen since is being read.
struct Previous {
    days: i64,
    answers: HashMap<String, Answer>,
}

/// One period of the chart: {key, label, heading}.
struct Period {
    key: String,
    label: String,
    heading: String,
}

/// What the answers add up to, kept until something it is made of changes:
/// the store changes many times a second while agents work, and a window
/// holds thousands of buckets.
struct Figures {
    metric: String,
    environments: Vec<Environment>,
    summary: Json,
    model: Json,
    notices: Vec<String>,
    /// Every provider with usage, the hidden ones too: (id, label).
    providers: Vec<(String, String)>,
}

#[derive(Clone)]
struct Account {
    driver: String,
    name: String,
    checked_at: String,
    windows: Vec<Json>,
    /// The freshest read that knew the reset credits, and where to redeem
    /// them.
    credits_at: String,
    credits: Json,
    redeem: Redeem,
    kinds: Vec<Kind>,
    /// Redeeming through a hub also clears the cooldown it holds for the
    /// account, so the freshest hub target wins the redemption outright.
    /// Not over `kinds`: the hub's credit is none of the kinds the user is
    /// asked about, so each is redeemed where it was read.
    hub_at: String,
    hub_redeem: Redeem,
}

pub struct Usage {
    bridge: Bridge,
    me: Me<Usage>,
    mc: Rc<dyn Mc>,
    clock: Clock,
    zone: Zone,
    active: bool,
    open: bool,
    metric: String,
    window_days: i64,
    environment: String,
    answers: HashMap<String, Answer>,
    previous: Option<Previous>,
    /// The providers the user hid: one that appears later is shown.
    hidden: Vec<String>,
    /// The model whose own figures are on the page: (provider, model).
    opened: Option<(String, String)>,
    /// None once the answers, or what of them is counted, changed.
    figures: Option<Figures>,
    /// Bumped by every read; an answer lands only if nothing was asked since.
    generation: u64,
    refreshing: i32,
    /// Each followed environment's `config` shape, and its providers.
    configs: HashMap<String, SubId>,
    providers: HashMap<String, Vec<Json>>,
    /// And its usage-limit sources (hubs): `config.usageLimitSources`.
    sources: HashMap<String, Vec<Json>>,
    /// When each environment's limits were last asked for, and those in
    /// flight.
    limits_asked: HashMap<String, DateTime<Utc>>,
    limits_in_flight: HashSet<String>,
    /// The rows of reset credits shown since the page opened, and the row
    /// each account is spending one from: one at a time. Bumped on every
    /// opening.
    offers: Vec<Offer>,
    redeeming: HashMap<String, String>,
    openings: u64,
    /// Accounts whose reset was answered, and the environment whose limits
    /// are yet to be read since: until then the rows still offer the credit
    /// just used.
    settling: HashMap<String, String>,
}

impl Controller for Usage {
    fn new(init: Init<'_, Self>) -> Self {
        Usage {
            bridge: init.bridge,
            me: init.me,
            mc: init.mc,
            clock: Rc::new(Utc::now),
            zone: Zone::system(),
            active: false,
            open: false,
            metric: "limits".into(),
            window_days: 30,
            environment: String::new(),
            answers: HashMap::new(),
            previous: None,
            hidden: Vec::new(),
            opened: None,
            figures: None,
            generation: 0,
            refreshing: 0,
            configs: HashMap::new(),
            providers: HashMap::new(),
            sources: HashMap::new(),
            limits_asked: HashMap::new(),
            limits_in_flight: HashSet::new(),
            offers: Vec::new(),
            redeeming: HashMap::new(),
            openings: 0,
            settling: HashMap::new(),
        }
    }

    fn activate(&mut self, engine: &Engine) {
        if self.active {
            return;
        }
        self.active = true;
        let kept = Settings::of(engine)
            .device_value(PREFERENCES)
            .unwrap_or(Json::Null);
        if let Some(metric) = kept.get("metric").and_then(Json::as_str)
            && METRICS.contains(&metric)
        {
            self.metric = metric.to_owned();
        }
        if let Some(days) = kept.get("windowDays").and_then(Json::as_i64)
            && WINDOWS.contains(&days)
        {
            self.window_days = days;
        }
        self.hidden = list(&kept, "hidden")
            .iter()
            .filter_map(|id| id.as_str().map(str::to_owned))
            .collect();
        let me = self.me.clone();
        self.bridge.watch(engine, "route", move |engine, route| {
            let open = at_kind(route, "usage");
            me.run(engine, |c, engine| c.set_open(engine, open));
        });
        // An environment that comes, goes, or drops changes who is asked.
        let me = self.me.clone();
        self.mc.on_ready_changed(Box::new(move |engine, _| {
            me.run(engine, |c, engine| {
                if c.open {
                    c.update(engine);
                }
            });
        }));
        let me = self.me.clone();
        store::on_changed(engine, move |engine| {
            me.run(engine, |c, engine| {
                if c.open {
                    c.update(engine);
                }
            });
        });
        let route = self.bridge.published(engine, "route");
        self.set_open(engine, route.is_some_and(|r| at_kind(&r, "usage")));
        self.publish(engine);
    }

    fn attach(&mut self, engine: &Engine, _window: &Window) {
        // usage.open is Navigation's, with the other pages the palette offers.
        Commands::of(engine).add(
            engine,
            "usage.refresh",
            &keymap::command_label("usage.refresh"),
            |engine| {
                let bridge = Bridge::of(engine);
                if !bridge
                    .published(engine, "route")
                    .is_some_and(|r| at_kind(&r, "usage"))
                {
                    controller::with::<Navigation, _>(engine, |n, engine| {
                        n.open(engine, Route::Usage)
                    });
                }
                bridge.dispatch(engine, "usage.refresh", Json::Null);
            },
        );
    }

    fn handle(&mut self, engine: &Engine, action: &str, payload: &Json) -> bool {
        if !self.active || !action.starts_with("usage.") || action == "usage.open" {
            return false;
        }
        match action {
            "usage.metric" => {
                let metric = text(payload, "metric");
                if !METRICS.contains(&metric.as_str()) || metric == self.metric {
                    return true;
                }
                let from_limits = self.metric == "limits";
                self.metric = metric;
                self.keep(engine);
                // Usage is not read while limits show; what was read before
                // may be old.
                if self.open && from_limits {
                    self.read(engine, false);
                }
                if self.open {
                    self.update(engine);
                }
                self.publish(engine);
            }
            "usage.window" => {
                let days = payload.get("days").and_then(Json::as_i64).unwrap_or(0);
                if !WINDOWS.contains(&days) || days == self.window_days {
                    return true;
                }
                self.choose_window(days);
                self.keep(engine);
                if self.open {
                    if self.metric != "limits" {
                        self.read(engine, false);
                    }
                    self.update(engine);
                }
                self.publish(engine);
            }
            "usage.provider" => {
                let id = text(payload, "id");
                if id.is_empty() {
                    return true;
                }
                match self.hidden.iter().position(|hidden| *hidden == id) {
                    Some(at) => {
                        self.hidden.remove(at);
                    }
                    None => self.hidden.push(id),
                }
                self.figures = None;
                self.keep(engine);
                self.publish(engine);
            }
            "usage.model" => {
                let model = (text(payload, "provider"), text(payload, "model"));
                self.opened = (self.opened.as_ref() != Some(&model)).then_some(model);
                self.figures = None;
                self.publish(engine);
            }
            "usage.environment" => {
                let id = text(payload, "id");
                if !id.is_empty() && !self.environments(engine).contains(&id) {
                    return true;
                }
                self.environment = id;
                self.figures = None;
                if self.open {
                    self.update(engine);
                }
                self.publish(engine);
            }
            "usage.refresh" => {
                if !self.open || self.refreshing > 0 {
                    return true;
                }
                if self.metric == "limits" {
                    self.refresh_limits(engine, true);
                } else {
                    self.read(engine, true);
                }
            }
            "usage.resetCredit" => {
                if self.open {
                    self.redeem(engine, &text(payload, "key"), &text(payload, "creditId"));
                }
            }
            _ => return false,
        }
        true
    }
}

impl Usage {
    /// Reads the time from `clock` instead of the system's.
    pub fn set_clock(&mut self, clock: impl Fn() -> DateTime<Utc> + 'static) {
        self.clock = Rc::new(clock);
    }

    /// Reads the window's days and the labels of its hours in `zone`.
    pub fn set_zone(&mut self, zone: Zone) {
        self.zone = zone;
    }

    fn known(&self, engine: &Engine) -> Vec<Environment> {
        environments_of(engine, self.mc.as_ref())
    }

    fn environments(&self, engine: &Engine) -> Vec<String> {
        self.known(engine).into_iter().map(|e| e.id).collect()
    }

    fn online(&self, engine: &Engine, id: &str) -> bool {
        self.known(engine).iter().any(|e| e.id == id && e.online)
    }

    fn label(&self, engine: &Engine, id: &str) -> String {
        let label = self
            .known(engine)
            .into_iter()
            .find(|e| e.id == id)
            .map(|e| e.label)
            .unwrap_or_default();
        if label.is_empty() {
            id.to_owned()
        } else {
            label
        }
    }

    fn keep(&self, engine: &Engine) {
        Settings::of(engine).write_device(
            engine,
            PREFERENCES,
            json!({"metric": self.metric, "windowDays": self.window_days, "hidden": self.hidden}),
        );
    }

    /// Open, the page reads and follows what it shows; closed, nothing is
    /// read or followed for a page nobody sees.
    fn set_open(&mut self, engine: &Engine, open: bool) {
        if open == self.open {
            return;
        }
        self.open = open;
        if !open {
            self.generation += 1;
            self.openings += 1;
            self.offers.clear();
            self.settling.clear();
            self.opened = None;
            self.figures = None;
            self.unfollow();
            self.publish(engine);
            return;
        }
        if self.metric != "limits" {
            self.read(engine, false);
        }
        self.update(engine);
    }

    /// Asks whoever is not yet asked: limits are followed while they show;
    /// usage is read again for environments that came, went, or came back.
    fn update(&mut self, engine: &Engine) {
        if !self.open {
            return;
        }
        if !self.environment.is_empty() && !self.environments(engine).contains(&self.environment) {
            self.environment.clear();
            self.figures = None;
        }
        if self.metric == "limits" {
            self.follow(engine);
            self.refresh_limits(engine, false);
        } else {
            self.unfollow();
            let mut asked: Vec<String> = self.answers.keys().cloned().collect();
            let mut wanted = self.targets(engine);
            asked.sort();
            wanted.sort();
            let mut changed = asked != wanted;
            for id in &wanted {
                let offline = self.answers.get(id).is_some_and(|a| a.status == "offline");
                if offline == self.online(engine, id) {
                    changed = true;
                }
            }
            if changed {
                self.read(engine, false);
            }
        }
        self.publish(engine);
    }

    /// The figures of the window shown stay until the one chosen has some; a
    /// window gone back to before then is the one still shown.
    fn choose_window(&mut self, days: i64) {
        let answers = std::mem::take(&mut self.answers);
        let left = std::mem::replace(&mut self.window_days, days);
        self.figures = None;
        if self.previous.is_none() && answers.values().any(|a| compatible(&a.summary)) {
            self.previous = Some(Previous {
                days: left,
                answers,
            });
        }
        if let Some(previous) = self.previous.take_if(|previous| previous.days == days) {
            self.answers = previous.answers;
        }
    }

    /// The answers on the page and the window they are of.
    fn shown(&self) -> (i64, &HashMap<String, Answer>) {
        match &self.previous {
            Some(previous) => (previous.days, &previous.answers),
            None => (self.window_days, &self.answers),
        }
    }

    /// The answers changed: the window chosen replaces the one before once it
    /// has figures, or none are to come.
    fn answered(&mut self) {
        self.figures = None;
        let mut answers = self.answers.values();
        if answers.clone().any(|a| compatible(&a.summary))
            || !answers.any(|a| a.status == "scanning")
        {
            self.previous = None;
        }
    }

    fn targets(&self, engine: &Engine) -> Vec<String> {
        self.environments(engine)
            .into_iter()
            .filter(|id| self.environment.is_empty() || *id == self.environment)
            .collect()
    }

    /// The window drawn: whole local days ending today, or the past 24 hours
    /// to the minute, bucketed by hour.
    fn window(&self) -> Json {
        let now = (self.clock)();
        let mut window = Map::new();
        window.insert("timeZone".into(), self.zone.id.clone().into());
        if self.window_days == 1 {
            let until = Utc
                .timestamp_opt(now.timestamp() - now.timestamp().rem_euclid(60), 0)
                .single()
                .unwrap_or(now);
            let since = until - Duration::hours(24);
            window.insert("resolution".into(), "hour".into());
            window.insert("sinceTime".into(), iso(since).into());
            window.insert("untilTime".into(), iso(until).into());
            window.insert(
                "sinceDay".into(),
                day_text(self.zone.at(since).date_naive()).into(),
            );
            window.insert(
                "untilDay".into(),
                day_text(self.zone.at(until).date_naive()).into(),
            );
            return Json::Object(window);
        }
        let today = self.zone.at(now).date_naive();
        window.insert("resolution".into(), "day".into());
        window.insert(
            "sinceDay".into(),
            day_text(today - Duration::days(self.window_days - 1)).into(),
        );
        window.insert("untilDay".into(), day_text(today).into());
        Json::Object(window)
    }

    /// Every chosen environment is asked for its summary; `rescan` fetches
    /// prices first, as the user's refresh does. The last numbers stay until
    /// new ones land.
    fn read(&mut self, engine: &Engine, rescan: bool) {
        if !self.open {
            return;
        }
        self.generation += 1;
        let generation = self.generation;
        let mut answers = HashMap::new();
        for id in self.targets(engine) {
            let mut answer = self.answers.get(&id).cloned().unwrap_or_default();
            if !self.online(engine, &id) {
                answer = Answer {
                    status: "offline".into(),
                    ..Answer::default()
                };
            } else {
                answer.status = "scanning".into();
            }
            answers.insert(id, answer);
        }
        self.answers = answers;
        self.answered();
        let input = self.window();
        let mut scanning: Vec<String> = self
            .answers
            .iter()
            .filter(|(_, a)| a.status == "scanning")
            .map(|(id, _)| id.clone())
            .collect();
        scanning.sort();
        for id in scanning {
            // What is held stays until the exact figures land; only where
            // nothing is are the saved ones worth asking for.
            let exact = compatible(&self.answers[&id].summary);
            let ask = Ask {
                generation,
                environment: id.clone(),
                window: input.clone(),
                rescan,
                exact,
            };
            if !rescan {
                self.summarize(engine, ask);
                continue;
            }
            self.refreshing += 1;
            // New prices or not, the history is read again.
            let me = self.me.clone();
            self.mc.call(
                &id,
                "server.refreshUsageRates",
                json!({}),
                Box::new(move |engine, _| {
                    me.run(engine, |c, engine| c.summarize(engine, ask));
                }),
            );
        }
        self.publish(engine);
    }

    fn summarize(&mut self, engine: &Engine, ask: Ask) {
        if ask.generation != self.generation {
            if ask.rescan {
                self.refreshing -= 1;
            }
            self.publish(engine);
            return;
        }
        let me = self.me.clone();
        let mut input = ask.window.clone();
        if !ask.exact {
            input["provisional"] = json!(true);
        }
        self.mc.call(
            &ask.environment.clone(),
            "server.getUsageSummary",
            input,
            Box::new(move |engine, result| {
                me.run(engine, |c, engine| c.on_summary(engine, ask, result));
            }),
        );
    }

    fn on_summary(&mut self, engine: &Engine, ask: Ask, result: Result<Json, McError>) {
        let current =
            ask.generation == self.generation && self.answers.contains_key(&ask.environment);
        // Saved figures show at once, and the exact ones are asked for.
        let saved = current && !ask.exact && result.as_ref().is_ok_and(provisional);
        if ask.rescan && !saved {
            self.refreshing -= 1;
        }
        if !current {
            self.publish(engine);
            return;
        }
        let answer = match result {
            Err(_) => Answer {
                status: "failed".into(),
                ..Answer::default()
            },
            Ok(summary) => Answer {
                status: if saved { "scanning" } else { "ready" }.into(),
                summary: if summary.is_object() {
                    summary
                } else {
                    Json::Null
                },
                window: ask.window.clone(),
            },
        };
        self.answers.insert(ask.environment.clone(), answer);
        self.answered();
        if saved {
            self.summarize(engine, Ask { exact: true, ..ask });
        }
        self.publish(engine);
    }

    /// Each chosen environment re-reads its providers' limits; the answers
    /// come as `config.providers`. Unless the user asked, not within five
    /// minutes of the last.
    fn refresh_limits(&mut self, engine: &Engine, manual: bool) {
        let now = (self.clock)();
        for id in self.targets(engine) {
            if !self.online(engine, &id) || self.limits_in_flight.contains(&id) {
                continue;
            }
            if !manual
                && self
                    .limits_asked
                    .get(&id)
                    .is_some_and(|asked| (now - *asked).num_seconds() < LIMITS_THROTTLE_SECS)
            {
                continue;
            }
            self.limits_asked.insert(id.clone(), now);
            self.limits_in_flight.insert(id.clone());
            self.refreshing += 1;
            let me = self.me.clone();
            let environment = id.clone();
            self.mc.call(
                &id,
                "server.refreshProviders",
                json!({}),
                Box::new(move |engine, result: Result<Json, McError>| {
                    me.run(engine, |c, engine| {
                        c.limits_in_flight.remove(&environment);
                        c.settled(&environment);
                        c.refreshing -= 1;
                        if let Ok(result) = result
                            && let Some(providers) =
                                result.get("providers").and_then(Json::as_array)
                            && c.configs.contains_key(&environment)
                        {
                            c.providers.insert(environment, providers.clone());
                        }
                        c.publish(engine);
                    });
                }),
            );
        }
        self.publish(engine);
    }

    /// While limits show, each chosen environment's config says what its
    /// providers have left.
    fn follow(&mut self, engine: &Engine) {
        let environments: Vec<String> = self
            .targets(engine)
            .into_iter()
            .filter(|id| self.online(engine, id))
            .collect();
        let gone: Vec<String> = self
            .configs
            .keys()
            .filter(|id| !environments.contains(id))
            .cloned()
            .collect();
        for id in gone {
            if let Some(sub) = self.configs.remove(&id) {
                self.mc.unsubscribe(sub);
            }
            self.providers.remove(&id);
            self.sources.remove(&id);
        }
        for id in environments {
            if self.configs.contains_key(&id) {
                continue;
            }
            let shape = json!({"type": "config", "environment": id});
            let me = self.me.clone();
            let environment = id.clone();
            let sub = self.mc.subscribe(
                shape,
                Box::new(move |engine, frame| {
                    let frame = Json::Object(frame.clone());
                    me.run(engine, |c, engine| {
                        c.on_config(engine, &environment, &frame)
                    });
                }),
                None,
            );
            self.configs.insert(id, sub);
        }
    }

    fn on_config(&mut self, engine: &Engine, environment: &str, frame: &Json) {
        match text(frame, "t").as_str() {
            "config" => {
                let providers = array(&object(frame, "config"), "providers");
                self.providers.insert(environment.to_owned(), providers);
            }
            "config.providers" => {
                let providers = array(frame, "providers");
                self.providers.insert(environment.to_owned(), providers);
            }
            "config.usageLimitSources" => {
                let sources = array(frame, "sources");
                self.sources.insert(environment.to_owned(), sources);
            }
            _ => return,
        }
        self.settled(environment);
        self.publish(engine);
    }

    /// The environment's limits were read, or could not be: what its rows
    /// offer is as good as it gets, and can be used.
    fn settled(&mut self, environment: &str) {
        self.settling.retain(|_, read| read != environment);
    }

    fn unfollow(&mut self) {
        for (_, sub) in self.configs.drain() {
            self.mc.unsubscribe(sub);
        }
        self.providers.clear();
        self.sources.clear();
    }

    /// What the answers add up to, worked out again only once something it is
    /// made of changed.
    fn figures(&mut self, engine: &Engine) -> &Figures {
        let environments = self.known(engine);
        let kept = self
            .figures
            .take_if(|kept| kept.metric == self.metric && kept.environments == environments);
        let figures = kept.unwrap_or_else(|| self.merge(engine, environments));
        self.figures.insert(figures)
    }

    /// The chosen environments' summaries merged, null while none has
    /// answered. What was left out is said in the notices.
    fn merge(&self, engine: &Engine, environments: Vec<Environment>) -> Figures {
        struct Contribution<'a> {
            id: &'a str,
            summary: &'a Json,
            window: &'a Json,
        }
        let (days, answers) = self.shown();
        let mut figures = Figures {
            metric: self.metric.clone(),
            environments,
            summary: Json::Null,
            model: Json::Null,
            notices: Vec::new(),
            providers: Vec::new(),
        };
        let notices = &mut figures.notices;
        let mut current: Vec<Contribution<'_>> = Vec::new();
        let targets = self.targets(engine);
        let mut ids: Vec<&String> = answers.keys().filter(|id| targets.contains(id)).collect();
        ids.sort();
        let several = ids.len() > 1;
        for id in ids {
            let answer = &answers[id];
            if answer.status == "failed" || answer.status == "offline" {
                notices.push(if several {
                    format!("{} could not report usage.", self.label(engine, id))
                } else {
                    "This environment could not report usage.".into()
                });
                continue;
            }
            if empty(&answer.summary) {
                continue;
            }
            if !compatible(&answer.summary) {
                // A newer environment is left out too; then this app is the
                // one behind.
                let label = self.label(engine, id);
                notices.push(if contract_of(&answer.summary) > CONTRACT {
                    format!("{label} reports usage in a newer format. Update this app to show it.")
                } else {
                    format!("{label} runs an older server version and is excluded from totals.")
                });
                continue;
            }
            current.push(Contribution {
                id,
                summary: &answer.summary,
                window: &answer.window,
            });
        }
        if current.is_empty() {
            return figures;
        }

        // The newest read owns each transcript directory; ties go to the
        // lower id.
        current.sort_by(|a, b| {
            let left = instant(&text(a.summary, "readAt"));
            let right = instant(&text(b.summary, "readAt"));
            right.cmp(&left).then_with(|| a.id.cmp(b.id))
        });
        // The providers this app can name; the newest read names a plugin's.
        let mut names: HashMap<String, String> = USAGE_PROVIDERS
            .iter()
            .map(|(id, name)| ((*id).to_owned(), (*name).to_owned()))
            .collect();
        for contribution in current.iter().rev() {
            for source in list(contribution.summary, "sources") {
                let label = text(source, "label");
                if !label.is_empty() {
                    names.insert(source_provider(source), label);
                }
            }
        }
        let used: HashSet<String> = current
            .iter()
            .flat_map(|contribution| list(contribution.summary, "buckets"))
            .map(|bucket| text(bucket, "provider"))
            .collect();
        if used.iter().any(|id| !names.contains_key(id)) {
            notices.push(
                "Usage of a provider this app does not know is left out. Update this app to show it."
                    .into(),
            );
        }
        figures.providers = used
            .into_iter()
            .filter_map(|id| names.get(&id).map(|name| (id, name.clone())))
            .collect();
        let counts =
            |id: &str| names.contains_key(id) && !self.hidden.iter().any(|hidden| hidden == id);

        let mut owners: HashMap<String, &str> = HashMap::new();
        let mut duplicates: Vec<String> = Vec::new();
        for contribution in &current {
            for source in list(contribution.summary, "sources") {
                if text(source, "status") == "missing" || !counts(&source_provider(source)) {
                    continue;
                }
                let key = fingerprint(source);
                if owners.contains_key(&key) {
                    duplicates.push(format!(
                        "{}: {}",
                        self.label(engine, contribution.id),
                        text(&object(source, "fingerprint"), "resolvedHomePath")
                    ));
                    continue;
                }
                owners.insert(key, contribution.id);
            }
        }
        if !duplicates.is_empty() {
            notices.push(format!(
                "Counted once across environments sharing a transcript directory: {}",
                duplicates.join(", ")
            ));
        }

        let mut total = Spent::default();
        let mut providers: HashMap<String, Spent> = HashMap::new();
        let mut models: BTreeMap<(String, String), Spent> = BTreeMap::new();
        let mut periods: BTreeMap<String, Parts> = BTreeMap::new();
        // Each provider's part of each period, which the chart draws, and the
        // opened model's. A period is counted from the start of the window
        // its summary was asked over: while a read is in flight that
        // environment still shows its last answer, asked over an earlier
        // window, and keeps its place on the chart.
        let mut places: HashMap<i64, Parts> = HashMap::new();
        let mut trend: HashMap<i64, Parts> = HashMap::new();
        // Plugin sources that other sources already count, and their
        // accounts by name: a proxy pooling several says what each used.
        let mut beside: BTreeMap<String, Spent> = BTreeMap::new();
        let mut beside_accounts: BTreeMap<String, BTreeMap<String, Spent>> = BTreeMap::new();
        // The providers whose figures are the last saved ones.
        let mut refreshing: HashSet<String> = HashSet::new();
        let hourly = days == 1;
        // Records the owning reads could not understand, said once for all.
        let mut skipped = 0.0;
        for contribution in &current {
            let mut owned: HashSet<String> = HashSet::new();
            let mut aside: HashSet<String> = HashSet::new();
            for source in list(contribution.summary, "sources") {
                if text(source, "status") == "missing"
                    || owners.get(&fingerprint(source)) != Some(&contribution.id)
                {
                    continue;
                }
                skipped += number(source, "malformedRecords");
                let provider = source_provider(source);
                if source.get("refreshing") == Some(&Json::Bool(true)) {
                    refreshing.insert(provider.clone());
                }
                if source.get("countsInTotals").and_then(Json::as_bool) == Some(false) {
                    let accounts = beside_accounts.entry(provider.clone()).or_default();
                    for account in list(source, "accounts") {
                        let name = text(account, "account");
                        if name.is_empty() {
                            continue;
                        }
                        *accounts.entry(name).or_default() += &Spent::known(
                            number(account, "costUsd"),
                            number(account, "totalTokens"),
                            number(account, "requests"),
                        );
                    }
                    aside.insert(provider);
                    continue;
                }
                // Distinct within a directory; buckets would count a
                // session once a day.
                let sessions = number(source, "distinctSessions");
                providers.entry(provider.clone()).or_default().sessions += sessions;
                owned.insert(provider);
                total.sessions += sessions;
            }
            for bucket in list(contribution.summary, "buckets") {
                let provider = text(bucket, "provider");
                if aside.contains(&provider) {
                    *beside.entry(provider).or_default() += &Spent::of(bucket);
                    continue;
                }
                if !owned.contains(&provider) {
                    continue;
                }
                let spent = Spent::of(bucket);
                let period = text(bucket, if hourly { "hourStart" } else { "day" });
                let place = place_of(bucket, contribution.window, hourly);
                let model = (provider.clone(), text(bucket, "model"));
                total += &spent;
                *providers.entry(provider.clone()).or_default() += &spent;
                add_part(periods.entry(period).or_default(), &provider, &spent);
                add_part(places.entry(place).or_default(), &provider, &spent);
                if self.opened.as_ref() == Some(&model) {
                    add_part(trend.entry(place).or_default(), &provider, &spent);
                }
                *models.entry(model).or_default() += &spent;
            }
        }

        if skipped > 0.0 {
            notices.push(skipped_notice(skipped));
        }

        let by_tokens = self.metric == "tokens";
        // The metric's biggest first; what is as big keeps its place.
        let biggest = |a: &Spent, b: &Spent| {
            if by_tokens || a.cost == b.cost {
                b.tokens.total_cmp(&a.tokens)
            } else {
                b.cost.total_cmp(&a.cost)
            }
        };
        // Whichever metric ranks them, the chart and the tables keep each
        // provider in one place.
        let mut series: Vec<&String> = providers
            .iter()
            .filter(|(_, sum)| sum.tokens > 0.0 || sum.cost > 0.0)
            .map(|(id, _)| id)
            .collect();
        series.sort_by_key(|id| provider_place(id));
        let mut ranked = series.clone();
        ranked.sort_by(|a, b| biggest(&providers[*a], &providers[*b]));
        let provider_rows: Vec<Json> = ranked
            .iter()
            .map(|id| {
                let sum = &providers[*id];
                json!({
                    "id": id,
                    "label": names[*id],
                    "costUsd": sum.cost,
                    "totalTokens": sum.tokens,
                    "sessions": sum.sessions,
                    "refreshing": refreshing.contains(*id),
                })
            })
            .collect();
        let series_rows: Vec<Json> = series
            .iter()
            .map(|id| json!({"id": id, "label": names[*id]}))
            .collect();
        let beside_rows: Vec<Json> = beside
            .iter()
            .filter(|(_, sum)| sum.records > 0.0 || sum.tokens > 0.0)
            .map(|(id, sum)| {
                let mut accounts: Vec<(&String, &Spent)> = beside_accounts
                    .get(id)
                    .map(|accounts| {
                        accounts
                            .iter()
                            .filter(|(_, sum)| sum.records > 0.0 || sum.tokens > 0.0)
                            .collect()
                    })
                    .unwrap_or_default();
                accounts.sort_by(|(_, a), (_, b)| biggest(a, b));
                let accounts: Vec<Json> = accounts
                    .into_iter()
                    .map(|(name, sum)| {
                        json!({
                            "label": name,
                            "costUsd": sum.cost,
                            "totalTokens": sum.tokens,
                            "requests": sum.records,
                        })
                    })
                    .collect();
                json!({
                    "id": id,
                    "label": names[id],
                    "costUsd": sum.cost,
                    "totalTokens": sum.tokens,
                    "requests": sum.records,
                    "accounts": accounts,
                })
            })
            .collect();
        let mut model_list: Vec<(&(String, String), &Spent)> = models.iter().collect();
        model_list.sort_by(|(_, a), (_, b)| biggest(a, b));
        let model_rows: Vec<Json> = model_list
            .iter()
            .map(|((provider, model), sum)| {
                json!({
                    "provider": provider,
                    "label": names[provider],
                    "model": model,
                    "costUsd": sum.cost,
                    "totalTokens": sum.tokens,
                    "unpriced": sum.unpriced_whole(),
                    "unpricedTokens": sum.unpriced_tokens,
                    "refreshing": refreshing.contains(provider),
                })
            })
            .collect();
        let amounts = |parts: Option<&Parts>| -> (Vec<f64>, Vec<f64>) {
            series
                .iter()
                .map(|id| parts.and_then(|p| p.get(*id)).copied().unwrap_or_default())
                .unzip()
        };
        let period_rows: Vec<Json> = periods
            .iter()
            .rev()
            .map(|(key, parts)| {
                let (cost, used) = amounts(Some(parts));
                json!({
                    "key": key,
                    "label": self.period_name(key, hourly),
                    "costUsd": cost.iter().sum::<f64>(),
                    "totalTokens": used.iter().sum::<f64>(),
                    "parts": {"costUsd": cost, "totalTokens": used},
                })
            })
            .collect();

        // The chart: every period of the window the newest read was asked
        // over, the quiet ones too, with each listed provider's part of it.
        let charted = self.periods(current[0].window, hourly);
        let chart_rows = chart(&charted, |place| amounts(places.get(&place)));
        figures.model = self
            .opened
            .as_ref()
            .and_then(|opened| Some((opened, models.get(opened)?)))
            .map(|((provider, model), spent)| {
                let rows = chart(&charted, |place| {
                    let part = trend.get(&place).and_then(|parts| parts.get(provider));
                    let (cost, used) = part.copied().unwrap_or_default();
                    (vec![cost], vec![used])
                });
                json!({
                    "provider": provider,
                    "model": model,
                    "costUsd": spent.cost,
                    "totalTokens": spent.tokens,
                    "unpriced": spent.unpriced_whole(),
                    "unpricedTokens": spent.unpriced_tokens,
                    "perMillionUsd": spent.per_million(),
                    "cacheHitRate": (spent.input() > 0.0).then(|| spent.cached / spent.input()),
                    "tokens": spent.token_types(),
                    "reasoningTokens": spent.reasoning,
                    "costs": spent.costs(),
                    "chart": rows,
                    "refreshing": refreshing.contains(provider),
                })
            })
            .unwrap_or(Json::Null);
        figures.summary = json!({
            "costUsd": total.cost,
            "totalTokens": total.tokens,
            "sessions": total.sessions,
            "unpricedShare": if total.tokens > 0.0 { total.unpriced_tokens / total.tokens } else { 0.0 },
            "cacheSavingsUsd": total.savings,
            "cachedInputTokens": total.cached,
            "uncachedInputTokens": total.uncached,
            "cacheCreationTokens": total.creation,
            "outputTokens": total.output,
            "costs": total.costs(),
            "refreshing": series.iter().any(|id| refreshing.contains(*id)),
            "providers": provider_rows,
            "series": series_rows,
            "beside": beside_rows,
            "models": model_rows,
            "periods": period_rows,
            "chart": chart_rows,
        });
        figures
    }

    /// `Mar 10`, or the hour in the user's zone.
    fn period_name(&self, key: &str, hourly: bool) -> String {
        if hourly {
            instant(key)
                .map(|at| hour_name(at, &self.zone))
                .unwrap_or_default()
        } else {
            day_of(key).map(month_day).unwrap_or_default()
        }
    }

    /// Every period of `window`, oldest first.
    fn periods(&self, window: &Json, hourly: bool) -> Vec<Period> {
        let mut keys: Vec<String> = Vec::new();
        if hourly {
            if let (Some(since), Some(until)) = (
                instant(&text(window, "sinceTime")),
                instant(&text(window, "untilTime")),
            ) {
                let mut hour = since;
                while hour < until {
                    keys.push(iso(hour));
                    hour += Duration::hours(1);
                }
            }
        } else if let (Some(since), Some(until)) = (
            day_of(&text(window, "sinceDay")),
            day_of(&text(window, "untilDay")),
        ) {
            let mut day = since;
            while day <= until {
                keys.push(day_text(day));
                day += Duration::days(1);
            }
        }
        // An hour is read out against the day the window ends on
        // (formatRelativeHourShort).
        let today = instant(&text(window, "untilTime")).map(|at| self.zone.at(at).date_naive());
        keys.into_iter()
            .map(|key| {
                let label = self.period_name(&key, hourly);
                let mut heading = label.clone();
                if hourly && let (Some(hour), Some(today)) = (instant(&key), today) {
                    let hour = self.zone.at(hour);
                    heading = match (today - hour.date_naive()).num_days() {
                        0 => format!("{label} today"),
                        1 => format!("{label} yesterday"),
                        _ => month_day_hour(hour),
                    };
                }
                Period {
                    key,
                    label,
                    heading,
                }
            })
            .collect()
    }

    /// The followed environments' accounts, one per driver and email with the
    /// freshest read winning, pooled per driver and window. Remembers where
    /// each account's banked reset credit is redeemed. With them, every
    /// provider that has some, the hidden ones too.
    fn limits(&mut self, engine: &Engine) -> (Json, Vec<(String, String)>) {
        let mut order: Vec<String> = Vec::new();
        let mut accounts: HashMap<String, Account> = HashMap::new();
        let mut notices: Vec<String> = Vec::new();
        let mut ids: Vec<String> = self.providers.keys().cloned().collect();
        for id in self.sources.keys() {
            if !ids.contains(id) {
                ids.push(id.clone());
            }
        }
        ids.sort();
        let several = self.environments(engine).len() > 1;
        let later = |a: &str, b: &str| instant(a) > instant(b);
        let mut merge = |key: String, next: Account| {
            let Some(known) = accounts.get_mut(&key) else {
                order.push(key.clone());
                accounts.insert(key, next);
                return;
            };
            if later(&next.checked_at, &known.checked_at) {
                known.checked_at = next.checked_at.clone();
                known.windows = next.windows.clone();
            }
            // Credits and their redemption target travel together.
            if !empty(&next.credits)
                && (empty(&known.credits) || later(&next.credits_at, &known.credits_at))
            {
                known.credits = next.credits.clone();
                known.credits_at = next.credits_at.clone();
                known.redeem = next.redeem.clone();
                known.kinds = next.kinds.clone();
            }
            if !next.hub_redeem.environment_id.is_empty()
                && (known.hub_at.is_empty() || later(&next.hub_at, &known.hub_at))
            {
                known.hub_at = next.hub_at.clone();
                known.hub_redeem = next.hub_redeem.clone();
            }
        };
        for id in &ids {
            let prefix = if several {
                format!("{} · ", self.label(engine, id))
            } else {
                String::new()
            };
            for provider in self.providers.get(id).cloned().unwrap_or_default() {
                if !provider
                    .get("enabled")
                    .and_then(Json::as_bool)
                    .unwrap_or(true)
                    || !provider
                        .get("installed")
                        .and_then(Json::as_bool)
                        .unwrap_or(true)
                    || text(&provider, "availability") == "unavailable"
                    || provider.get("usageLimits").is_none()
                {
                    continue;
                }
                let limits = object(&provider, "usageLimits");
                let driver = text(&provider, "driver");
                let mut name = text(&provider, "displayName");
                if name.is_empty() {
                    name = driver_label(&driver)
                        .map(str::to_owned)
                        .unwrap_or_else(|| text(&provider, "instanceId"));
                }
                let hidden = self.hides(&driver);
                let unavailable = object(&limits, "unavailable");
                if !empty(&unavailable) {
                    if text(&unavailable, "reason") == "unsupported" {
                        continue;
                    }
                    if hidden {
                        continue;
                    }
                    let message = text(&unavailable, "message");
                    notices.push(format!(
                        "{prefix}{name}: {}",
                        if message.is_empty() {
                            "Could not read limits."
                        } else {
                            &message
                        }
                    ));
                    continue;
                }
                let windows = array(&limits, "windows");
                if windows.is_empty() {
                    if !hidden {
                        notices.push(format!("{prefix}{name}: No limits reported."));
                    }
                    continue;
                }
                let email = text(&object(&provider, "auth"), "email").to_lowercase();
                let key = format!(
                    "{driver}:{}",
                    if email.is_empty() {
                        format!("{id}:{}", text(&provider, "instanceId"))
                    } else {
                        email
                    }
                );
                let checked_at = text(&limits, "checkedAt");
                let credits = object(&limits, "resetCredits");
                let input = json!({"instanceId": text(&provider, "instanceId")});
                merge(
                    key,
                    Account {
                        driver,
                        name,
                        checked_at: checked_at.clone(),
                        windows,
                        credits_at: checked_at,
                        kinds: kinds(&credits, id, &input),
                        credits,
                        redeem: Redeem {
                            environment_id: id.clone(),
                            input,
                        },
                        hub_at: String::new(),
                        hub_redeem: Redeem::default(),
                    },
                );
            }
        }
        // Every hub account, those an environment also signs in to included:
        // the hub may hold the fresher read of the same subscription.
        for id in &ids {
            let prefix = if several {
                format!("{} · ", self.label(engine, id))
            } else {
                String::new()
            };
            for source in self.sources.get(id).cloned().unwrap_or_default() {
                let source_label = format!("{prefix}{}", text(&source, "label"));
                let source_accounts = array(&source, "accounts");
                if !text(&source, "error").is_empty() {
                    notices.push(format!("{source_label}: {}", text(&source, "error")));
                } else if source_accounts.is_empty() {
                    notices.push(format!("{source_label}: No accounts reported."));
                }
                for account in source_accounts {
                    let limits = object(&account, "usageLimits");
                    let windows = array(&limits, "windows");
                    if limits.get("unavailable").is_some() || windows.is_empty() {
                        continue;
                    }
                    let driver = text(&account, "driver");
                    let email = text(&account, "email").trim().to_lowercase();
                    let account_id = text(&account, "id");
                    let key = format!(
                        "{driver}:{}",
                        if email.is_empty() {
                            format!("{}:{account_id}", text(&source, "id"))
                        } else {
                            email.clone()
                        }
                    );
                    // A hub only names the account by its file when it has no
                    // address.
                    let mut name = account_id.clone();
                    if name.to_lowercase().ends_with(".json") {
                        name.truncate(name.len() - 5);
                    }
                    if !email.is_empty() {
                        name = source_label.clone();
                    }
                    let checked_at = text(&limits, "checkedAt");
                    let credits = object(&limits, "resetCredits");
                    let credit_id = text(&credits, "nextCreditId");
                    let mut input = json!({
                        "sourceId": text(&source, "id"),
                        "accountId": account_id,
                    });
                    let kinds = kinds(&credits, id, &input);
                    let redeem = if credit_id.is_empty() {
                        Redeem::default()
                    } else {
                        input["creditId"] = json!(credit_id);
                        Redeem {
                            environment_id: id.clone(),
                            input,
                        }
                    };
                    merge(
                        key,
                        Account {
                            driver,
                            name,
                            checked_at: checked_at.clone(),
                            windows,
                            credits_at: checked_at.clone(),
                            credits,
                            kinds,
                            redeem: redeem.clone(),
                            hub_at: checked_at,
                            hub_redeem: redeem,
                        },
                    );
                }
            }
        }

        // Each account's session reset orders it within its pool, soonest
        // first.
        let session_reset = |account: &Account| {
            account
                .windows
                .iter()
                .filter(|w| text(w, "kind") == "session")
                .filter_map(|w| instant(&text(w, "resetsAt")))
                .min()
        };
        order.sort_by(
            |a, b| match (session_reset(&accounts[a]), session_reset(&accounts[b])) {
                (Some(left), Some(right)) => left.cmp(&right),
                (Some(_), None) => Ordering::Less,
                (None, Some(_)) => Ordering::Greater,
                (None, None) => Ordering::Equal,
            },
        );

        let mut drivers: Vec<String> = Vec::new();
        for key in &order {
            let driver = &accounts[key].driver;
            if !drivers.contains(driver) {
                drivers.push(driver.clone());
            }
        }
        // The drivers the page knows come first.
        drivers.sort_by_key(|d| usize::from(driver_label(d).is_none()));
        for offer in &mut self.offers {
            offer.live = false;
        }
        let mut pools = Vec::new();
        for driver in &drivers {
            if self.hides(driver) {
                continue;
            }
            let mut window_keys: Vec<String> = Vec::new();
            let mut members: HashMap<String, Vec<Json>> = HashMap::new();
            let mut firsts: HashMap<String, Json> = HashMap::new();
            let mut credits = Vec::new();
            for key in &order {
                let account = &accounts[key];
                if account.driver != *driver {
                    continue;
                }
                for window in &account.windows {
                    let window_key = format!("{}:{}", text(window, "kind"), text(window, "id"));
                    if !window_keys.contains(&window_key) {
                        window_keys.push(window_key.clone());
                        firsts.insert(window_key.clone(), window.clone());
                    }
                    members.entry(window_key).or_default().push(json!({
                        "name": account.name,
                        "usedPercent": number(window, "usedPercent"),
                        "resetsAt": text(window, "resetsAt"),
                    }));
                }
                credits.extend(self.credit_rows(key, account));
            }
            window_keys.sort_by(|a, b| {
                let (left, right) = (&firsts[a], &firsts[b]);
                kind_rank(&text(left, "kind"))
                    .cmp(&kind_rank(&text(right, "kind")))
                    .then_with(|| text(left, "id").cmp(&text(right, "id")))
            });
            let mut windows = Vec::new();
            for window_key in &window_keys {
                let list = &members[window_key];
                let mut used = 0.0;
                let mut soonest: Option<(DateTime<Utc>, String)> = None;
                for member in list {
                    used += number(member, "usedPercent");
                    let at = text(member, "resetsAt");
                    if at.is_empty() {
                        continue;
                    }
                    let parsed = instant(&at);
                    // An unreadable time is first only when none is readable.
                    let sooner = match (&soonest, parsed) {
                        (None, _) => true,
                        (Some((known, _)), Some(parsed)) => parsed < *known,
                        _ => false,
                    };
                    if sooner && let Some(parsed) = parsed {
                        soonest = Some((parsed, at));
                    }
                }
                windows.push(json!({
                    "key": window_key,
                    "label": text(&firsts[window_key], "label"),
                    "remainingPercent": (100.0 - used / list.len() as f64).round() as i64,
                    "resetsAt": soonest.map(|(_, at)| at).unwrap_or_default(),
                    "accounts": list,
                }));
            }
            pools.push(json!({
                "driver": driver,
                "label": driver_label(driver)
                    .map(str::to_owned)
                    .unwrap_or_else(|| accounts[&order[0]].name.clone()),
                "windows": windows,
                "credits": credits,
            }));
        }
        // An account whose limits cannot be read any more still says what came
        // of its reset.
        for offer in &self.offers {
            if !offer.label.is_empty()
                && !offer.status.is_empty()
                && !accounts.contains_key(&offer.account)
            {
                notices.push(format!(
                    "{} · {}: {}",
                    offer.name, offer.label, offer.status
                ));
            }
        }
        let providers = drivers
            .iter()
            .map(|driver| {
                let id = usage_provider(driver);
                (id.to_owned(), usage_name(id))
            })
            .collect();
        (json!({"pools": pools, "notices": notices}), providers)
    }

    /// Whether the user hid the provider a driver's usage counts under.
    fn hides(&self, driver: &str) -> bool {
        let id = usage_provider(driver);
        self.hidden.iter().any(|hidden| hidden == id)
    }

    /// The providers the page can leave out, in their places: `found` has
    /// something to show, and the hidden ones stay to be shown again.
    fn filter(&self, mut found: Vec<(String, String)>) -> Vec<Json> {
        for id in &self.hidden {
            if !found.iter().any(|(known, _)| known == id) {
                found.push((id.clone(), usage_name(id)));
            }
        }
        found.sort_by_key(|(id, _)| provider_place(id));
        found
            .iter()
            .map(
                |(id, label)| json!({"id": id, "label": label, "shown": !self.hidden.contains(id)}),
            )
            .collect()
    }

    /// The account's banked reset credits, with what came of using them: a
    /// row for each kind, and for each kind used up since the page opened,
    /// or one for the total.
    fn credit_rows(&mut self, key: &str, account: &Account) -> Vec<Json> {
        let using = self.redeeming.get(key).cloned();
        let settling = self.settling.contains_key(key);
        let mut rows = Vec::new();
        for kind in &account.kinds {
            // Two of one label are told apart by their credit.
            let twin = account
                .kinds
                .iter()
                .filter(|k| k.label == kind.label)
                .count()
                > 1;
            let row = if twin {
                format!("{key}:{}:{}", kind.label, kind.credit_id)
            } else {
                format!("{key}:{}", kind.label)
            };
            let status = self.offer(Offer {
                key: row.clone(),
                account: key.to_owned(),
                name: account.name.clone(),
                label: kind.label.clone(),
                credit_id: kind.credit_id.clone(),
                redeem: kind.redeem.clone(),
                live: true,
                status: String::new(),
            });
            rows.push(json!({
                "key": row,
                "account": key,
                "name": account.name,
                "label": kind.label,
                "description": kind.description,
                "creditId": kind.credit_id,
                "available": kind.available,
                "nextExpiresAt": kind.expires_at,
                "busy": using.as_ref() == Some(&row),
                "waiting": settling || using.as_ref().is_some_and(|used| *used != row),
                "status": status,
            }));
        }
        for offer in &self.offers {
            let busy = using.as_ref() == Some(&offer.key);
            if offer.live
                || offer.account != key
                || offer.label.is_empty()
                || (offer.status.is_empty() && !busy)
            {
                continue;
            }
            rows.push(json!({
                "key": offer.key,
                "account": key,
                "name": account.name,
                "label": offer.label,
                "available": 0,
                "busy": busy,
                "waiting": false,
                "status": offer.status,
            }));
        }
        if !account.kinds.is_empty() {
            return rows;
        }

        let available = account
            .credits
            .get("availableCount")
            .and_then(Json::as_i64)
            .unwrap_or(0);
        let busy = using.as_deref() == Some(key);
        let target = if account.hub_redeem.environment_id.is_empty() {
            &account.redeem
        } else {
            &account.hub_redeem
        };
        let status = self.offer(Offer {
            key: key.to_owned(),
            account: key.to_owned(),
            name: account.name.clone(),
            label: String::new(),
            credit_id: String::new(),
            redeem: target.clone(),
            live: true,
            status: String::new(),
        });
        if available > 0 || !status.is_empty() || busy {
            rows.push(json!({
                "key": key,
                "account": key,
                "name": account.name,
                "available": available,
                "nextExpiresAt": text(&account.credits, "nextExpiresAt"),
                "busy": busy,
                "waiting": settling || (using.is_some() && !busy),
                "status": status,
            }));
        }
        rows
    }

    /// Remembers a row the page shows; what came of using it last.
    fn offer(&mut self, mut offer: Offer) -> String {
        match self.offers.iter_mut().find(|known| known.key == offer.key) {
            Some(known) => {
                offer.status = std::mem::take(&mut known.status);
                *known = offer;
                known.status.clone()
            }
            None => {
                self.offers.push(offer);
                String::new()
            }
        }
    }

    /// Spends one banked reset credit of the row `key`, where its credits
    /// were read. A kind is spent only by the credit the user was asked
    /// about, `credit_id`. What came of it stays beside the credits until the
    /// page closes.
    fn redeem(&mut self, engine: &Engine, key: &str, credit_id: &str) {
        let Some(offer) = self.offers.iter_mut().find(|offer| offer.key == key) else {
            return;
        };
        if self.redeeming.contains_key(&offer.account) || self.settling.contains_key(&offer.account)
        {
            return;
        }
        if !offer.live || offer.credit_id != credit_id {
            if !offer.label.is_empty() {
                offer.status = "This reset is no longer offered, so nothing was used.".into();
                self.publish(engine);
            }
            return;
        }
        if offer.redeem.environment_id.is_empty() {
            return;
        }
        offer.status.clear();
        let target = offer.redeem.clone();
        let account = offer.account.clone();
        // A kind refills only what it says, which need not be every window.
        let applied = if offer.label.is_empty() {
            "Reset applied. Your windows have cleared."
        } else {
            "Reset applied."
        };
        self.redeeming.insert(account.clone(), key.to_owned());
        let session = self.openings;
        let me = self.me.clone();
        let key = key.to_owned();
        let environment = target.environment_id.clone();
        self.mc.call(
            &target.environment_id,
            "provider.consumeResetCredit",
            target.input,
            Box::new(move |engine, result| {
                me.run(engine, |c, engine| {
                    c.redeeming.remove(&account);
                    if session != c.openings {
                        // Opened again since: the row is free, and says nothing of it.
                        c.publish(engine);
                        return;
                    }
                    let ok = result.is_ok();
                    let mut status = match &result {
                        Err(error) => error.message.clone(),
                        Ok(answer) => text(answer, "warning"),
                    };
                    if let Ok(answer) = &result
                        && status.is_empty()
                    {
                        status = match text(answer, "outcome").as_str() {
                            "reset" => applied,
                            "nothingToReset" => "Nothing to reset right now.",
                            "noCredit" => "No reset credit left.",
                            "alreadyRedeemed" => "That credit was already redeemed.",
                            _ => "",
                        }
                        .into();
                    }
                    if status.is_empty() {
                        status = "Could not use the reset credit.".into();
                    }
                    if let Some(offer) = c.offers.iter_mut().find(|offer| offer.key == key) {
                        offer.status = status;
                    }
                    // The windows and the balance are read again; until they
                    // are, the account's credits cannot be used.
                    if ok {
                        c.refresh_limits(engine, true);
                        if c.limits_in_flight.contains(&environment) {
                            c.settling.insert(account, environment);
                        }
                    }
                    c.publish(engine);
                });
            }),
        );
        self.publish(engine);
    }

    fn publish(&mut self, engine: &Engine) {
        if !self.active {
            return;
        }
        let limits_shown = self.metric == "limits";
        let chosen = self.targets(engine);
        let mut environments = Vec::new();
        let mut scanning = false;
        for id in self.environments(engine) {
            let answer = self.answers.get(&id).cloned().unwrap_or_default();
            let mut status = if self.online(engine, &id) {
                answer.status.clone()
            } else {
                "offline".into()
            };
            if status.is_empty() {
                status = "scanning".into();
            }
            if status == "ready" && !compatible(&answer.summary) {
                status = "outdated".into();
            }
            if chosen.contains(&id) && status == "scanning" {
                scanning = true;
            }
            environments.push(json!({
                "id": id,
                "label": self.label(engine, &id),
                "status": status,
            }));
        }
        let (mut merged, mut model, mut notices) = (Json::Null, Json::Null, Vec::new());
        let (mut limits, mut providers) = (json!({}), Vec::new());
        if self.open && limits_shown {
            (limits, providers) = self.limits(engine);
        } else if self.open {
            let figures = self.figures(engine);
            merged = figures.summary.clone();
            model = figures.model.clone();
            notices = figures.notices.clone();
            providers = figures.providers.clone();
        }
        let hidden_all =
            !providers.is_empty() && providers.iter().all(|(id, _)| self.hidden.contains(id));
        let shown_days = self.shown().0;
        // Why there is nothing to show, and what will show there and when.
        let (mut message, mut detail) = ("", "");
        if chosen.is_empty() {
            (message, detail) = if limits_shown {
                (
                    "Connect an environment to see limits.",
                    "Once one is connected, its limits show here.",
                )
            } else {
                (
                    "Connect an environment to see usage.",
                    "Once one is connected, its cost and tokens show here.",
                )
            };
        } else if limits_shown {
            if self.open
                && array(&limits, "pools").is_empty()
                && array(&limits, "notices").is_empty()
            {
                (message, detail) = if hidden_all {
                    (
                        "Every provider with limits is hidden.",
                        "Show one to see what is left of its limits.",
                    )
                } else {
                    (
                        "No provider on the selected environments reports subscription limits.",
                        "Limits show here once a provider reports them.",
                    )
                };
            }
        } else if merged.is_null() {
            if scanning {
                message = "Reading session history…";
                detail = "Cost and tokens show here as each one is read.";
            }
        } else if array(&merged, "periods").is_empty() && hidden_all {
            message = "Every provider with usage in this window is hidden.";
            detail = "Show one to see its cost and tokens.";
        } else if array(&merged, "periods").is_empty() {
            message = "No activity in this window.";
            detail = if shown_days == 90 {
                "Cost and tokens show here after an agent's next turn."
            } else {
                "Pick a longer window, or wait for an agent's next turn."
            };
        }
        let now = self.zone.at((self.clock)());
        let waiting = if shown_days == self.window_days {
            String::new()
        } else {
            format!(
                "Reading the {}… The {} stay until then.",
                window_words(self.window_days),
                window_words(shown_days)
            )
        };
        let window_label = if shown_days == 1 {
            format!(
                "{} to {}",
                month_day_hour(now - Duration::hours(24)),
                month_day_hour(now)
            )
        } else {
            format!(
                "{} to {}",
                month_day(now.date_naive() - Duration::days(shown_days - 1)),
                month_day(now.date_naive())
            )
        };
        let providers = self.filter(providers);
        self.bridge.publish(engine, MODEL_KEY, model);
        self.bridge.publish(
            engine,
            KEY,
            json!({
                "open": self.open,
                "metric": self.metric,
                "windowDays": self.window_days,
                "windowLabel": window_label,
                "shownDays": shown_days,
                "waiting": waiting,
                "providers": providers,
                "environmentId": self.environment,
                "environments": environments,
                "scanning": !limits_shown && scanning,
                "refreshing": self.refreshing > 0,
                "notices": notices,
                "message": message,
                "detail": detail,
                "summary": merged,
                "limits": limits,
            }),
        );
    }
}
