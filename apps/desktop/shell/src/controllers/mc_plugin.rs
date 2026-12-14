//! `mcPlugins`, desktop-qt's McPluginController: the plugins each
//! environment's MC runs (packages/contracts plugin.ts), and their UI parts.
//! Every online environment's `plugins` shape is followed; the files a
//! plugin's manifest names (pages, thread looks, slots, its settings page,
//! icon and screenshots) are fetched with `plugins.file` and kept under the
//! cache by environment, plugin and revision, so a new version is loaded from
//! its own files and an unchanged one is not fetched again.
//!
//! Publishes `mcPlugins`: {environments [{id, label, plugins [PluginEntry +
//! {environment, iconUrl, screenshotUrls [{url, caption}], settingsPageUrl,
//! checking, filesError (why one of its files could not be fetched; a
//! restart asks again)}]}],
//! pages [{key ("<plugin>/<page>@<revision>"), pluginId, pageId, pluginName,
//! title, icon, url, error, environments [ids]}], one per page whatever runs
//! it, threadKinds {"<environment>/<plugin>/<kind>": {label, rowMark,
//! header}} of running plugins, slots [{slot, url, pluginId, environment,
//! order}]}. A page's `url` is empty while its file is on its way; `error`
//! says why it never will be.
//!
//! Actions: `mcPlugins.enable {environment, id}` (asks for the permissions
//! the plugin wants first, and enables it only with them), `.disable`,
//! `.restart`, `.rescan {environment}`, `.compile` (compiles a package's MC
//! code without enabling it; its entry is `checking` meanwhile); what the MC
//! refuses is toasted.
//!
//! UI parts reach their MC part through the `McPlugins` singleton:
//! `call(environment, id, method, input)` answers with `answered(request,
//! result, error)`, and `watch(environment, id, topic)` follows a topic with
//! `published(watch, value)` until `unwatch(watch)` (PluginContext.qml wraps
//! both). `saveSettings(environment, id, settings)` is answered the same way,
//! so the page that saves them can show what the plugin refuses. The
//! singleton does not need the controller: it asks the MC itself.

use std::cell::{Cell, RefCell};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::rc::Rc;

use ljos::prelude::QmlValue;
use ljos::prelude::{Atom, Cx, Engine, QmlObject, Value, qml_impl, qml_singleton};
use serde_json::{Map, json};
use url::Url;

use crate::bridge::Bridge;
use crate::controller::{self, Controller, Init, Me};
use crate::controllers::menus::Menus;
use crate::controllers::toasts::Toasts;
use crate::json::Json;
use crate::mc::{Mc, McError, SubId};
use crate::store;

const KEY: &str = "mcPlugins";

/// What is told when something the controller keeps has changed.
type Listener = Rc<dyn Fn(&Engine)>;

/// What is told of each listing an environment sends.
type ListedListener = Rc<dyn Fn(&Engine, &str, Option<&[Json]>)>;

#[derive(Default)]
struct Listeners {
    pages: RefCell<Vec<Listener>>,
    running: RefCell<Vec<Listener>>,
    slots: RefCell<Vec<Listener>>,
    listed: RefCell<Vec<ListedListener>>,
}

#[derive(Default)]
struct CacheDir(RefCell<Option<PathBuf>>);

/// Says where fetched files are kept (`<cache>/mc-plugins`); the launch does,
/// before the controllers start. Without one they go to the temporary
/// directory.
pub fn set_cache_dir(engine: &Engine, dir: PathBuf) {
    *engine.extension::<CacheDir>().0.borrow_mut() = Some(dir);
}

/// Runs `f` whenever the pages the window's tabs show have changed
/// (McPluginController::pagesChanged); once no controller is running.
pub fn on_pages_changed(engine: &Engine, f: impl Fn(&Engine) + 'static) {
    engine
        .extension::<Listeners>()
        .pages
        .borrow_mut()
        .push(Rc::new(f));
}

/// Runs `f` whenever what [`keeps_unlisted`] answers may have changed
/// (McPluginController::runningChanged).
pub fn on_running_changed(engine: &Engine, f: impl Fn(&Engine) + 'static) {
    engine
        .extension::<Listeners>()
        .running
        .borrow_mut()
        .push(Rc::new(f));
}

/// Runs `f` whenever the published slot parts have changed: what
/// [`slot_ready`] answers may have.
pub fn on_slots_changed(engine: &Engine, f: impl Fn(&Engine) + 'static) {
    engine
        .extension::<Listeners>()
        .slots
        .borrow_mut()
        .push(Rc::new(f));
}

/// Runs `f` with each listing of an environment's plugins, in the order the
/// MC sent them, and with `None` once the environment's plugins are dropped
/// (it went offline): what one listing showed is not lost to the next, as
/// it can be to a handler that reads [`plugin_entry`] later.
pub fn on_listed(engine: &Engine, f: impl Fn(&Engine, &str, Option<&[Json]>) + 'static) {
    engine
        .extension::<Listeners>()
        .listed
        .borrow_mut()
        .push(Rc::new(f));
}

/// Whether the threads plugin `id` keeps out of the sidebar stay out: while
/// it runs on `environment`, or until that environment's plugins are known.
/// Once the plugin stops or goes, its threads are listed like any other.
/// True too when the controller is busy or absent, as before its plugins are
/// known.
pub fn keeps_unlisted(engine: &Engine, environment: &str, id: &str) -> bool {
    controller::with::<McPlugin, _>(engine, |c, _| c.keeps_unlisted(environment, id))
        .unwrap_or(true)
}

/// Whether plugin `id` runs on any environment: what a core entry point the
/// plugin owns (a command, a settings row) follows. False while no
/// environment's plugins are known, and when the controller is absent.
pub fn is_running(engine: &Engine, id: &str) -> bool {
    controller::with::<McPlugin, _>(engine, |c, _| c.is_running(id)).unwrap_or(false)
}

/// Whether plugin `id`'s part for `slot` is loaded on any environment: what
/// a core entry point that opens that part follows, as a plugin can run
/// while its part could not be fetched. False when the controller is absent.
pub fn slot_ready(engine: &Engine, id: &str, slot: &str) -> bool {
    controller::with::<McPlugin, _>(engine, |c, _| {
        c.slots
            .iter()
            .any(|part| text(part, "pluginId") == id && text(part, "slot") == slot)
    })
    .unwrap_or(false)
}

/// The published pages, for the window's tabs.
pub fn pages(engine: &Engine) -> Vec<Json> {
    controller::with::<McPlugin, _>(engine, |c, _| c.pages.clone()).unwrap_or_default()
}

/// One environment's listing of plugin `id` (`PluginEntry`), for a native
/// handler of a plugin contribution (the snapshot plugin's global
/// shortcut is the desktop's to hold): whether it runs, what it was
/// granted and its settings are what such a handler follows. `None` while
/// that environment's plugins are not known, or when it has no such
/// plugin (an MC from before it, in a cluster mid-upgrade).
pub fn plugin_entry(engine: &Engine, environment: &str, id: &str) -> Option<Json> {
    controller::with::<McPlugin, _>(engine, |c, _| {
        c.plugins
            .get(environment)?
            .iter()
            .find(|entry| text(entry, "id") == id)
            .cloned()
    })
    .flatten()
}

/// Saves plugin `id`'s `settings` on `environment` (`plugins.saveSettings`),
/// which the MC merges over what it holds, as its settings page does, or
/// with `fill` only for the keys it holds nothing for; `done` hears the
/// MC's answer.
pub fn save_plugin_settings(
    engine: &Engine,
    environment: &str,
    id: &str,
    settings: Json,
    fill: bool,
    done: impl FnOnce(&Engine, Result<Json, McError>) + 'static,
) {
    let mut input = json!({"id": id, "settings": settings});
    if fill {
        input["fillMissing"] = json!(true);
    }
    ask_mc(engine, environment, "plugins.saveSettings", input, done);
}

/// Turns plugin `id` on on `environment`, accepting the permissions named
/// (`plugins.enable`); `done` hears the MC's answer. For an upgrade
/// migration only: the permissions it names are ones the feature it
/// replaced already exercised.
pub fn enable_plugin(
    engine: &Engine,
    environment: &str,
    id: &str,
    accept: &[&str],
    done: impl FnOnce(&Engine, Result<Json, McError>) + 'static,
) {
    ask_mc(
        engine,
        environment,
        "plugins.enable",
        json!({"id": id, "acceptPermissions": accept}),
        done,
    );
}

fn ask_mc(
    engine: &Engine,
    environment: &str,
    method: &str,
    input: Json,
    done: impl FnOnce(&Engine, Result<Json, McError>) + 'static,
) {
    match controller::mc(engine) {
        Some(mc) => mc.call(environment, method, input, Box::new(done)),
        None => {
            engine.call_at(engine.now(), move |engine| {
                done(engine, Err(McError::new("not connected")));
            });
        }
    }
}

fn listed(engine: &Engine, environment: &str, plugins: Option<&[Json]>) {
    let listeners = engine.extension::<Listeners>().listed.borrow().clone();
    for listener in listeners {
        let (environment, plugins) = (environment.to_owned(), plugins.map(<[Json]>::to_vec));
        Bridge::of(engine).defer(engine, move |engine| {
            listener(engine, &environment, plugins.as_deref())
        });
    }
}

fn notify(engine: &Engine, listeners: Vec<Listener>) {
    for listener in listeners {
        Bridge::of(engine).defer(engine, move |engine| listener(engine));
    }
}

fn text<'a>(value: &'a Json, field: &str) -> &'a str {
    value.get(field).and_then(Json::as_str).unwrap_or_default()
}

/// A name safe as one directory of the cache.
fn segment(name: &str) -> String {
    let safe: String = name
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') {
                c
            } else {
                '_'
            }
        })
        .collect();
    if safe.is_empty() || safe == "." || safe == ".." {
        "_".into()
    } else {
        safe
    }
}

fn running(entry: &Json) -> bool {
    text(entry, "status") == "running"
}

fn contributes(entry: &Json) -> &Json {
    &entry["contributes"]
}

/// The files a plugin's clients load: everything its manifest names while it
/// runs, and what the plugin list shows of it otherwise.
fn files_of(entry: &Json) -> Vec<String> {
    let parts = contributes(entry);
    let mut paths = vec![
        text(entry, "icon").to_owned(),
        text(parts, "settingsPage").to_owned(),
    ];
    for shot in entry["screenshots"].as_array().into_iter().flatten() {
        paths.push(text(shot, "path").to_owned());
    }
    if running(entry) {
        for page in parts["pages"].as_array().into_iter().flatten() {
            paths.push(text(page, "qml").to_owned());
        }
        for kind in parts["threadKinds"].as_array().into_iter().flatten() {
            paths.push(text(kind, "rowMark").to_owned());
            paths.push(text(kind, "header").to_owned());
        }
        for slot in parts["slots"].as_array().into_iter().flatten() {
            paths.push(text(slot, "qml").to_owned());
        }
    }
    let mut seen = HashSet::new();
    paths.retain(|path| !path.is_empty() && seen.insert(path.clone()));
    paths
}

fn file_url(path: &Path) -> String {
    Url::from_file_path(path).map_or_else(|()| path.to_string_lossy().into_owned(), String::from)
}

// -- The singleton the UI parts talk through ---------------------------------

/// A topic some UI parts follow, and the watches that share its
/// subscription.
#[derive(Default)]
struct Topic {
    subscription: Option<SubId>,
    watches: BTreeSet<i32>,
    last: Json,
    known: bool,
}

/// What `McPlugins` keeps: the requests and watches handed out, and the
/// topics. Not the controller's, so that a UI part is never refused because
/// the controller is running.
#[derive(Default)]
struct Channel {
    next_request: Cell<i32>,
    next_watch: Cell<i32>,
    topics: RefCell<HashMap<String, Topic>>,
    /// Watch → its topic.
    watches: RefCell<HashMap<i32, String>>,
}

impl Channel {
    fn of(engine: &Engine) -> Rc<Channel> {
        engine.extension::<Channel>()
    }

    /// Asks `method` of the MC serving `environment`; the answer comes as
    /// `answered`, after this returns.
    fn ask(&self, engine: &Engine, environment: &str, method: &str, input: Json) -> i32 {
        let request = self.next_request.get() + 1;
        self.next_request.set(request);
        match controller::mc(engine) {
            Some(mc) => mc.call(
                environment,
                method,
                input,
                Box::new(move |engine, result| match result {
                    Ok(result) => answered(engine, request, &result, ""),
                    Err(error) => answered(engine, request, &Json::Null, &error.message),
                }),
            ),
            None => {
                engine.call_at(engine.now(), move |engine| {
                    answered(engine, request, &Json::Null, "not connected");
                });
            }
        }
        request
    }

    fn watch(&self, engine: &Engine, environment: &str, id: &str, topic: &str) -> i32 {
        let Some(mc) = controller::mc(engine) else {
            return -1;
        };
        let key = format!("{environment}/{id}/{topic}");
        if !self.topics.borrow().contains_key(&key) {
            let shape = json!({
                "type": "plugin",
                "environment": environment,
                "id": id,
                "topic": topic,
            });
            let followed = key.clone();
            let subscription = mc.subscribe(
                shape,
                Box::new(move |engine, frame| {
                    if frame.get("t").and_then(Json::as_str) != Some("plugin") {
                        return;
                    }
                    let value = frame.get("value").cloned().unwrap_or(Json::Null);
                    Channel::of(engine).published(engine, &followed, value);
                }),
                None,
            );
            self.topics.borrow_mut().insert(
                key.clone(),
                Topic {
                    subscription: Some(subscription),
                    ..Topic::default()
                },
            );
        }
        let watch = self.next_watch.get() + 1;
        self.next_watch.set(watch);
        let known = {
            let mut topics = self.topics.borrow_mut();
            let followed = topics.entry(key.clone()).or_default();
            followed.watches.insert(watch);
            followed.known
        };
        self.watches.borrow_mut().insert(watch, key);
        if known {
            // After the caller has kept the watch, as when the MC answers.
            engine.call_at(engine.now(), move |engine| {
                let channel = Channel::of(engine);
                let value = channel.watches.borrow().get(&watch).and_then(|key| {
                    channel
                        .topics
                        .borrow()
                        .get(key)
                        .map(|t| (t.known, t.last.clone()))
                });
                if let Some((true, value)) = value {
                    publish_to(engine, watch, &value);
                }
            });
        }
        watch
    }

    /// What the topic `key` now says, to each of its watches.
    fn published(&self, engine: &Engine, key: &str, value: Json) {
        let watches: Vec<i32> = {
            let mut topics = self.topics.borrow_mut();
            let Some(followed) = topics.get_mut(key) else {
                return;
            };
            followed.last = value.clone();
            followed.known = true;
            followed.watches.iter().copied().collect()
        };
        for watch in watches {
            publish_to(engine, watch, &value);
        }
    }

    fn unwatch(&self, engine: &Engine, watch: i32) {
        let Some(key) = self.watches.borrow_mut().remove(&watch) else {
            return;
        };
        let subscription = {
            let mut topics = self.topics.borrow_mut();
            let Some(followed) = topics.get_mut(&key) else {
                return;
            };
            followed.watches.remove(&watch);
            if !followed.watches.is_empty() {
                return;
            }
            topics.remove(&key).and_then(|t| t.subscription)
        };
        if let (Some(id), Some(mc)) = (subscription, controller::mc(engine)) {
            mc.unsubscribe(id);
        }
    }
}

fn answered(engine: &Engine, request: i32, result: &Json, error: &str) {
    let Ok(object) = engine.singleton::<McPluginsObject>() else {
        return;
    };
    let result = if error.is_empty() {
        result.to_value()
    } else {
        Value::Undefined
    };
    let _ = McPluginsObject::emit_answered(
        &Cx::new(engine, object),
        request,
        result,
        Atom::from(error),
    );
}

fn publish_to(engine: &Engine, watch: i32, value: &Json) {
    let Ok(object) = engine.singleton::<McPluginsObject>() else {
        return;
    };
    let _ = McPluginsObject::emit_published(&Cx::new(engine, object), watch, value.to_value());
}

/// How a UI part reaches its plugin's MC part.
///
/// ```qml
/// const request = McPlugins.call(environment, "reviews", "list", {})
/// // onAnswered(request, result, error): error is "" when it worked
/// const watch = McPlugins.watch(environment, "reviews", "open")
/// // onPublished(watch, value); McPlugins.unwatch(watch) ends it
/// ```
#[derive(Debug, Default, QmlObject)]
// Not `uncreatable`: Ljós then cannot make the singleton either.
#[qml(module = "HalC2.Shell", name = "McPlugins")]
#[qml_singleton]
pub struct McPluginsObject {}

#[qml_impl]
impl McPluginsObject {
    #[qml(signal)]
    fn answered(request: i32, result: Value, error: Atom);
    #[qml(signal)]
    fn published(watch: i32, value: Value);

    /// Asks plugin `id` on `environment` (`plugins.call`).
    #[qml(invokable)]
    fn call(cx: &Cx, environment: Atom, id: Atom, method: Atom, input: Json) -> i32 {
        Channel::of(cx.engine).ask(
            cx.engine,
            &environment,
            "plugins.call",
            json!({"id": &*id, "method": &*method, "input": input}),
        )
    }

    /// Saves plugin `id`'s settings on `environment` (`plugins.saveSettings`).
    #[qml(invokable)]
    fn save_settings(cx: &Cx, environment: Atom, id: Atom, settings: Json) -> i32 {
        let settings = if settings.is_object() {
            settings
        } else {
            json!({})
        };
        Channel::of(cx.engine).ask(
            cx.engine,
            &environment,
            "plugins.saveSettings",
            json!({"id": &*id, "settings": settings}),
        )
    }

    /// Follows what plugin `id` publishes on `topic`. Watches of one topic
    /// share one subscription, and a later one is given the last value at
    /// once, so a part repeated per row costs one topic's traffic.
    #[qml(invokable)]
    fn watch(cx: &Cx, environment: Atom, id: Atom, topic: Atom) -> i32 {
        Channel::of(cx.engine).watch(cx.engine, &environment, &id, &topic)
    }

    #[qml(invokable)]
    fn unwatch(cx: &Cx, watch: i32) {
        Channel::of(cx.engine).unwatch(cx.engine, watch);
    }
}

// -- The controller ----------------------------------------------------------

/// One plugin's files at one revision.
#[derive(Default)]
struct Files {
    revision: String,
    runs: bool,
    /// Path → local file URL.
    urls: HashMap<String, String>,
    /// Path → why it could not be fetched.
    errors: HashMap<String, String>,
    pending: HashSet<String>,
}

/// The environments whose `plugins` shapes are followed, and the ones the MC
/// refused because it did not know them then (as right after it restarts).
/// A refused one is asked again once the store's roster has moved since it
/// was asked: the cluster has news of its members. Not before, so an
/// environment the MC does not know costs no frames while nothing changes.
struct Follows<Id> {
    /// Environment → its shape, the roster it was asked at, and its ask.
    asked: BTreeMap<String, (Id, u64, u64)>,
    /// Environment → the roster its refused shape was asked at.
    refused: HashMap<String, u64>,
    asks: u64,
}

impl<Id> Default for Follows<Id> {
    fn default() -> Self {
        Follows {
            asked: BTreeMap::new(),
            refused: HashMap::new(),
            asks: 0,
        }
    }
}

impl<Id: Copy> Follows<Id> {
    /// Forgets the environments no longer online: the shapes that followed
    /// them, to drop.
    fn leave(&mut self, online: &[String]) -> Vec<(String, Id)> {
        self.refused
            .retain(|environment, _| online.contains(environment));
        let gone: Vec<String> = self
            .asked
            .keys()
            .filter(|environment| !online.contains(environment))
            .cloned()
            .collect();
        gone.into_iter()
            .filter_map(|environment| {
                let (id, _, _) = self.asked.remove(&environment)?;
                Some((environment, id))
            })
            .collect()
    }

    /// The online environments to ask for at `roster`.
    fn wanted(&self, online: &[String], roster: u64) -> Vec<String> {
        online
            .iter()
            .filter(|environment| {
                !self.asked.contains_key(*environment)
                    && self.refused.get(*environment) != Some(&roster)
            })
            .cloned()
            .collect()
    }

    /// The number the next shape is asked as.
    fn next_ask(&mut self) -> u64 {
        self.asks += 1;
        self.asks
    }

    fn ask(&mut self, environment: String, id: Id, roster: u64, ask: u64) {
        self.refused.remove(&environment);
        self.asked.insert(environment, (id, roster, ask));
    }

    /// Whether `environment` is still followed by the shape asked as `ask`.
    fn current(&self, environment: &str, ask: u64) -> bool {
        self.asked
            .get(environment)
            .is_some_and(|(_, _, asked)| *asked == ask)
    }

    /// The MC refused the shape asked as `ask`: the shape to drop, unless a
    /// later one has replaced it.
    fn refuse(&mut self, environment: &str, ask: u64) -> Option<Id> {
        if !self.current(environment, ask) {
            return None;
        }
        let (id, roster, _) = self.asked.remove(environment)?;
        self.refused.insert(environment.to_owned(), roster);
        Some(id)
    }
}

pub struct McPlugin {
    bridge: Bridge,
    me: Me<McPlugin>,
    mc: Rc<dyn Mc>,
    active: bool,
    cache_dir: PathBuf,
    /// Each online environment's `plugins` shape, or its refusal.
    follows: Follows<SubId>,
    /// Environment → PluginEntry[].
    plugins: HashMap<String, Vec<Json>>,
    /// Environment → ids of the plugins running on it.
    running: HashMap<String, HashSet<String>>,
    /// "<environment>/<id>" → files.
    files: HashMap<String, Files>,
    pages: Vec<Json>,
    /// The published slot parts.
    slots: Vec<Json>,
    /// Page key → the url its tab shows.
    page_urls: HashMap<String, String>,
    /// "<environment>/<id>" of the packages whose code is being checked.
    checking: HashSet<String>,
}

impl Controller for McPlugin {
    fn new(init: Init<'_, Self>) -> Self {
        let cache_dir = init
            .engine
            .extension::<CacheDir>()
            .0
            .borrow()
            .clone()
            .unwrap_or_else(|| std::env::temp_dir().join("hal-c2-mc-plugins"));
        McPlugin {
            bridge: init.bridge,
            me: init.me,
            mc: init.mc,
            active: false,
            cache_dir,
            follows: Follows::default(),
            plugins: HashMap::new(),
            running: HashMap::new(),
            files: HashMap::new(),
            pages: Vec::new(),
            slots: Vec::new(),
            page_urls: HashMap::new(),
            checking: HashSet::new(),
        }
    }

    fn activate(&mut self, engine: &Engine) {
        if std::mem::replace(&mut self.active, true) {
            return;
        }
        // After a change the controller itself set off, rather than never.
        let me = self.me.clone();
        store::on_changed(engine, move |engine| {
            me.run_after(engine, |c, engine| c.follow(engine));
        });
        self.follow(engine);
        self.publish(engine);
    }

    fn handle(&mut self, engine: &Engine, action: &str, payload: &Json) -> bool {
        if !action.starts_with("mcPlugins.") {
            return false;
        }
        let environment = text(payload, "environment");
        let id = text(payload, "id");
        if action == "mcPlugins.rescan" {
            if !environment.is_empty() {
                self.request(
                    environment,
                    "plugins.rescan",
                    json!({}),
                    "The MC could not look for plugins",
                );
            }
            return true;
        }
        if environment.is_empty() || id.is_empty() {
            return true;
        }
        let input = json!({"id": id});
        match action {
            "mcPlugins.enable" => self.enable(engine, environment, id),
            "mcPlugins.disable" => self.request(
                environment,
                "plugins.disable",
                input,
                "The plugin could not be disabled",
            ),
            "mcPlugins.restart" => {
                self.retry(engine, environment, id);
                self.request(
                    environment,
                    "plugins.restart",
                    input,
                    "The plugin could not be restarted",
                );
            }
            "mcPlugins.compile" => self.compile(engine, environment, id),
            _ => return false,
        }
        true
    }
}

impl McPlugin {
    fn label(&self, engine: &Engine, environment: &str) -> String {
        let label = store::with(engine, |s| {
            text(&Json::Object(s.environment(environment)), "label").to_owned()
        });
        if label.is_empty() {
            environment.to_owned()
        } else {
            label
        }
    }

    /// Every online environment's plugins; an environment that goes offline
    /// takes its plugins with it until it is back. One the MC refused as
    /// unknown is asked again once the cluster has news of its members.
    fn follow(&mut self, engine: &Engine) {
        if !self.active {
            return;
        }
        let (online, roster): (Vec<String>, u64) = store::with(engine, |s| {
            let online = s
                .environments()
                .into_iter()
                .filter(|environment| s.environment_online(environment))
                .collect();
            (online, s.roster())
        });
        let gone = self.follows.leave(&online);
        let dropped = !gone.is_empty();
        for (environment, id) in gone {
            self.mc.unsubscribe(id);
            self.plugins.remove(&environment);
            listed(engine, &environment, None);
            // What could not be fetched from it is asked for again once it
            // is back.
            let prefix = format!("{environment}/");
            self.files.retain(|key, _| !key.starts_with(&prefix));
        }
        for environment in self.follows.wanted(&online, roster) {
            let shape = json!({"type": "plugins", "environment": environment});
            let (me, followed) = (self.me.clone(), environment.clone());
            let ask = self.follows.next_ask();
            let id = self.mc.subscribe(
                shape,
                Box::new(move |engine, frame| {
                    let plugins = match frame.get("t").and_then(Json::as_str) {
                        Some("plugins") => frame
                            .get("plugins")
                            .and_then(Json::as_array)
                            .cloned()
                            .unwrap_or_default(),
                        Some("error") => {
                            let followed = followed.clone();
                            me.run_after(engine, move |c, engine| {
                                c.refused(engine, &followed, ask)
                            });
                            return;
                        }
                        _ => return,
                    };
                    let followed = followed.clone();
                    me.run_after(engine, move |c, engine| {
                        // A listing run after its environment was dropped
                        // (gone offline, or asked again) is not news.
                        if !c.follows.current(&followed, ask) {
                            return;
                        }
                        // Recorded first, as the publish the files set off reads it.
                        c.plugins.insert(followed.clone(), plugins.clone());
                        listed(engine, &followed, Some(&plugins));
                        for entry in &plugins {
                            c.fetch(&followed, entry);
                        }
                        c.publish(engine);
                        c.note_running(engine);
                    });
                }),
                None,
            );
            self.follows.ask(environment, id, roster, ask);
        }
        if dropped {
            self.publish(engine);
            self.note_running(engine);
        }
    }

    /// The MC refused `environment`'s shape asked as `ask`: it did not know
    /// the environment then.
    fn refused(&mut self, engine: &Engine, environment: &str, ask: u64) {
        if let Some(id) = self.follows.refuse(environment, ask) {
            self.mc.unsubscribe(id);
            // News of the member may have come while the shape was out.
            self.follow(engine);
        }
    }

    pub fn is_running(&self, id: &str) -> bool {
        self.running.values().any(|ids| ids.contains(id))
    }

    pub fn keeps_unlisted(&self, environment: &str, id: &str) -> bool {
        self.running
            .get(environment)
            .is_none_or(|ids| ids.contains(id))
    }

    fn note_running(&mut self, engine: &Engine) {
        let now: HashMap<String, HashSet<String>> = self
            .plugins
            .iter()
            .map(|(environment, entries)| {
                let ids = entries
                    .iter()
                    .filter(|entry| running(entry))
                    .map(|entry| text(entry, "id").to_owned())
                    .collect();
                (environment.clone(), ids)
            })
            .collect();
        if now == self.running {
            return;
        }
        self.running = now;
        let listeners = engine.extension::<Listeners>().running.borrow().clone();
        notify(engine, listeners);
    }

    /// Where `path` of a plugin's files is kept. What a running plugin's
    /// clients load is kept apart from what the plugin list shows of it
    /// otherwise, so a directory QML has read never gains a file: Qt lists a
    /// directory once and then refuses files that were not in it.
    fn cache_path(
        &self,
        environment: &str,
        id: &str,
        revision: &str,
        runs: bool,
        path: &str,
    ) -> PathBuf {
        let mut file = self.cache_dir.join(segment(environment));
        file.push(segment(id));
        file.push(segment(revision));
        file.push(if runs { "running" } else { "listed" });
        for part in path.split('/').filter(|part| !part.is_empty()) {
            file.push(segment(part));
        }
        file
    }

    /// Fetches what the plugin's clients load at its current revision; a file
    /// already kept for that revision is not asked for again. None of them is
    /// shown until all have come, for the reason `cache_path` gives.
    fn fetch(&mut self, environment: &str, entry: &Json) {
        let id = text(entry, "id").to_owned();
        let revision = text(entry, "revision").to_owned();
        let runs = running(entry);
        if id.is_empty() || revision.is_empty() {
            return;
        }
        let key = format!("{environment}/{id}");
        let stale = self
            .files
            .get(&key)
            .is_none_or(|files| files.revision != revision || files.runs != runs);
        // What failed stays failed until the plugin starts, stops or changes
        // version, or the user restarts it (`retry`), so the list's other
        // news does not take a failed page back to loading.
        if stale {
            self.files.insert(
                key.clone(),
                Files {
                    revision: revision.clone(),
                    runs,
                    ..Files::default()
                },
            );
            // Only what the plugin is at now is kept, or every version it
            // went through would stay on the device. Nothing shows the other
            // versions' files any more.
            let kept = self.cache_path(environment, &id, &revision, runs, "");
            if let Some(version) = kept.parent() {
                for dir in [version.parent(), Some(version)].into_iter().flatten() {
                    for other in std::fs::read_dir(dir).into_iter().flatten().flatten() {
                        let path = other.path();
                        if path.is_dir() && path != version && path != kept {
                            let _ = std::fs::remove_dir_all(&path);
                        }
                    }
                }
            }
        }
        for path in files_of(entry) {
            let files = self.files.get_mut(&key).expect("just made");
            if files.urls.contains_key(&path)
                || files.errors.contains_key(&path)
                || files.pending.contains(&path)
            {
                continue;
            }
            let local = self.cache_path(environment, &id, &revision, runs, &path);
            let files = self.files.get_mut(&key).expect("just made");
            if local.exists() {
                files.urls.insert(path, file_url(&local));
                continue;
            }
            files.pending.insert(path.clone());
            let me = self.me.clone();
            let (environment, id, key, revision) = (
                environment.to_owned(),
                id.clone(),
                key.clone(),
                revision.clone(),
            );
            let asked = json!({"id": id, "path": path});
            self.mc.call(
                &environment.clone(),
                "plugins.file",
                asked,
                Box::new(move |engine, result| {
                    me.run(engine, |c, engine| {
                        c.fetched(
                            engine,
                            (&environment, &id, &key, &revision, runs, &path),
                            result,
                        );
                    });
                }),
            );
        }
    }

    /// Asks again for the files of plugin `id` on `environment` that could
    /// not be fetched: a restart is the way out its failure offers, and the
    /// MC lists a restarted plugin as it was.
    fn retry(&mut self, engine: &Engine, environment: &str, id: &str) {
        let key = format!("{environment}/{id}");
        let Some(files) = self.files.get_mut(&key) else {
            return;
        };
        if files.errors.is_empty() {
            return;
        }
        files.errors.clear();
        let entry = self
            .plugins
            .get(environment)
            .and_then(|entries| entries.iter().find(|e| text(e, "id") == id))
            .cloned();
        if let Some(entry) = entry {
            self.fetch(environment, &entry);
        }
        self.publish(engine);
    }

    /// `plugins.file` answered for `path` of the plugin at `revision`.
    fn fetched(
        &mut self,
        engine: &Engine,
        (environment, id, key, revision, runs, path): (&str, &str, &str, &str, bool, &str),
        result: Result<Json, crate::mc::McError>,
    ) {
        let local = self.cache_path(environment, id, revision, runs, path);
        let Some(files) = self.files.get_mut(key) else {
            return;
        };
        if files.revision != revision || files.runs != runs {
            return;
        }
        files.pending.remove(path);
        match result {
            Err(error) => {
                files.errors.insert(path.to_owned(), error.message);
            }
            // A newer version answered: its own list brings it.
            Ok(file) if text(&file, "revision") != revision => return,
            Ok(file) => {
                let content = text(&file, "content");
                let bytes = if text(&file, "encoding") == "base64" {
                    base64::Engine::decode(&base64::engine::general_purpose::STANDARD, content)
                        .unwrap_or_default()
                } else {
                    content.as_bytes().to_vec()
                };
                let kept = local
                    .parent()
                    .map_or(Ok(()), std::fs::create_dir_all)
                    .and_then(|()| std::fs::write(&local, &bytes));
                match kept {
                    Ok(()) => {
                        files.urls.insert(path.to_owned(), file_url(&local));
                    }
                    Err(error) => {
                        files.errors.insert(
                            path.to_owned(),
                            format!("{path} could not be kept: {error}"),
                        );
                    }
                }
            }
        }
        self.publish(engine);
    }

    fn publish(&mut self, engine: &Engine) {
        if !self.active {
            return;
        }
        let mut environments = Vec::new();
        let mut pages: Vec<Json> = Vec::new();
        let mut page_at: HashMap<String, usize> = HashMap::new();
        // Page key → the urls of its environments' copies that are ready.
        let mut offered: HashMap<String, Vec<String>> = HashMap::new();
        let mut tabs: HashMap<String, usize> = HashMap::new();
        let mut thread_kinds = Map::new();
        let mut slot_parts = Vec::new();
        let ids = store::with(engine, |s| s.environments());
        for environment in ids {
            let Some(entries) = self.plugins.get(&environment) else {
                continue;
            };
            let mut shown_plugins = Vec::new();
            for entry in entries {
                let id = text(entry, "id");
                let empty = Files::default();
                let files = self
                    .files
                    .get(&format!("{environment}/{id}"))
                    .unwrap_or(&empty);
                let current = files.revision == text(entry, "revision")
                    && files.runs == running(entry)
                    && files.pending.is_empty();
                let url = |path: &str| -> String {
                    if current {
                        files.urls.get(path).cloned().unwrap_or_default()
                    } else {
                        String::new()
                    }
                };
                let failed = |path: &str| -> String {
                    if current {
                        files.errors.get(path).cloned().unwrap_or_default()
                    } else {
                        String::new()
                    }
                };

                let mut shown = entry.as_object().cloned().unwrap_or_default();
                shown.insert("environment".into(), environment.clone().into());
                shown.insert("iconUrl".into(), url(text(entry, "icon")).into());
                let shots: Vec<Json> = entry["screenshots"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .map(|shot| json!({"url": url(text(shot, "path")), "caption": text(shot, "caption")}))
                    .collect();
                shown.insert("screenshotUrls".into(), shots.into());
                shown.insert(
                    "settingsPageUrl".into(),
                    url(text(contributes(entry), "settingsPage")).into(),
                );
                let key = format!("{environment}/{}", text(entry, "id"));
                shown.insert("checking".into(), self.checking.contains(&key).into());
                // Why a part of it could not be fetched, the first by path: a
                // running plugin can be missing a part this client draws.
                let files_error = files
                    .errors
                    .iter()
                    .min_by(|a, b| a.0.cmp(b.0))
                    .map(|(path, _)| failed(path))
                    .unwrap_or_default();
                shown.insert("filesError".into(), files_error.into());
                shown_plugins.push(Json::Object(shown));
                if !running(entry) {
                    continue;
                }

                let parts = contributes(entry);
                for page in parts["pages"].as_array().into_iter().flatten() {
                    let page_id = text(page, "id");
                    let path = text(page, "qml");
                    let page_key = format!("{id}/{page_id}");
                    // One tab per page, whichever environments run the
                    // plugin, as long as they run the same version of it: one
                    // page's code cannot be given another version's MC part to
                    // talk to, so an environment on another revision gets a
                    // tab of its own. The key names the version, so
                    // environments coming and going leave it alone.
                    let group = format!("{page_key}@{}", text(entry, "revision"));
                    if let Some(&at) = page_at.get(&group) {
                        if !url(path).is_empty() {
                            offered.entry(group.clone()).or_default().push(url(path));
                        }
                        let merged = &mut pages[at];
                        if let Some(list) = merged["environments"].as_array_mut() {
                            list.push(environment.clone().into());
                        }
                        if text(merged, "url").is_empty() && !url(path).is_empty() {
                            merged["url"] = url(path).into();
                            merged["error"] = "".into();
                        }
                        continue;
                    }
                    page_at.insert(group.clone(), pages.len());
                    if !url(path).is_empty() {
                        offered.entry(group.clone()).or_default().push(url(path));
                    }
                    pages.push(json!({
                        "key": group,
                        "pluginId": id,
                        "pageId": page_id,
                        "pluginName": text(entry, "name"),
                        "title": text(page, "title"),
                        "icon": text(page, "icon"),
                        "url": url(path),
                        "error": failed(path),
                        "environments": [environment],
                    }));
                    *tabs.entry(page_key).or_default() += 1;
                }
                for kind in parts["threadKinds"].as_array().into_iter().flatten() {
                    thread_kinds.insert(
                        format!("{environment}/{id}/{}", text(kind, "kind")),
                        json!({
                            "label": text(kind, "label"),
                            "rowMark": url(text(kind, "rowMark")),
                            "header": url(text(kind, "header")),
                        }),
                    );
                }
                for slot in parts["slots"].as_array().into_iter().flatten() {
                    let slot_url = url(text(slot, "qml"));
                    if slot_url.is_empty() {
                        continue;
                    }
                    slot_parts.push(json!({
                        "slot": text(slot, "slot"),
                        "url": slot_url,
                        "pluginId": id,
                        "environment": environment,
                        "order": slot["order"].as_i64().unwrap_or(0),
                    }));
                }
            }
            environments.push(json!({
                "id": environment,
                "label": self.label(engine, &environment),
                "plugins": shown_plugins,
            }));
        }
        // A page keeps the copy it shows while that copy is still ready: the
        // copies of one revision are interchangeable, and a page made anew
        // from another copy's url would lose whatever it held. Only the first
        // copy to be ready, or a new revision, sets it.
        let mut shown_urls = HashMap::new();
        for page in &mut pages {
            let key = text(page, "key").to_owned();
            if let Some(kept) = self.page_urls.get(&key)
                && offered.get(&key).is_some_and(|urls| urls.contains(kept))
            {
                page["url"] = kept.clone().into();
                page["error"] = "".into();
            }
            if !text(page, "url").is_empty() {
                shown_urls.insert(key, text(page, "url").to_owned());
            }
        }
        self.page_urls = shown_urls;
        // A page split by version says which environments each of its tabs
        // is for.
        for page in &mut pages {
            let page_key = format!("{}/{}", text(page, "pluginId"), text(page, "pageId"));
            if tabs.get(&page_key).copied().unwrap_or(0) < 2 {
                continue;
            }
            let labels: Vec<String> = page["environments"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Json::as_str)
                .map(|environment| self.label(engine, environment))
                .collect();
            page["title"] = format!("{} · {}", text(page, "title"), labels.join(", ")).into();
        }
        self.bridge.publish(
            engine,
            KEY,
            json!({
                "environments": environments,
                "pages": pages,
                "threadKinds": thread_kinds,
                "slots": slot_parts,
            }),
        );
        if slot_parts != self.slots {
            self.slots = slot_parts;
            let listeners = engine.extension::<Listeners>().slots.borrow().clone();
            notify(engine, listeners);
        }
        if pages != self.pages {
            self.pages = pages;
            let listeners = engine.extension::<Listeners>().pages.borrow().clone();
            notify(engine, listeners);
        }
    }

    /// A plugin runs only with the permissions it asks for, so the user sees
    /// each one, and why, before it starts.
    fn enable(&mut self, engine: &Engine, environment: &str, id: &str) {
        let entry = self
            .plugins
            .get(environment)
            .and_then(|entries| entries.iter().find(|e| text(e, "id") == id))
            .cloned()
            .unwrap_or(Json::Null);
        let mut accepted = Vec::new();
        let mut lines = Vec::new();
        for permission in entry["permissions"].as_array().into_iter().flatten() {
            accepted.push(text(permission, "id").to_owned());
            let reason = text(permission, "reason");
            let label = text(permission, "label");
            lines.push(if reason.is_empty() {
                format!("• {label}")
            } else {
                format!("• {label}: {reason}")
            });
        }
        if entry["runsCode"].as_bool().unwrap_or(false) {
            lines.push(format!(
                "It runs its own code inside the MC on {}.",
                self.label(engine, environment)
            ));
        }
        if entry["sandboxed"].as_bool().unwrap_or(false) {
            lines.push(format!(
                "Its nodes run in a sandbox on {}, with no network, home folder or environment.",
                self.label(engine, environment)
            ));
        }
        // The flows it lists beside the user's and the node types it adds.
        for (key, field, says) in [
            ("flows", "name", "Flows it ships"),
            ("nodeTypes", "label", "Node types it ships"),
        ] {
            let names: Vec<&str> = entry["contributes"][key]
                .as_array()
                .into_iter()
                .flatten()
                .map(|c| text(c, field))
                .filter(|n| !n.is_empty())
                .collect();
            if !names.is_empty() {
                lines.push(format!("{says}: {}", names.join(", ")));
            }
        }
        let input = json!({"id": id, "acceptPermissions": accepted});
        let failed = "The plugin could not be enabled";
        if lines.is_empty() {
            self.request(environment, "plugins.enable", input, failed);
            return;
        }
        let description = if accepted.is_empty() {
            lines.join("\n")
        } else {
            format!("It asks to:\n{}", lines.join("\n"))
        };
        let name = text(&entry, "name");
        let title = format!("Enable \"{}\"?", if name.is_empty() { id } else { name });
        let me = self.me.clone();
        let environment = environment.to_owned();
        let accepted = Rc::new(move |engine: &Engine| {
            let (environment, input) = (environment.clone(), input.clone());
            me.run(engine, |c, _| {
                c.request(&environment, "plugins.enable", input, failed);
            });
        });
        controller::with::<Menus, _>(engine, |menus, engine| {
            menus.confirm(
                engine,
                &title,
                &description,
                "Enable",
                false,
                Some(accepted),
                None,
            );
        });
    }

    /// Calls `method`; what the MC refuses is toasted as `failed`.
    /// Compiles a package's MC code without enabling it. A check that ran
    /// answers with what it found, which the `plugins` shape also brings.
    fn compile(&mut self, engine: &Engine, environment: &str, id: &str) {
        let key = format!("{environment}/{id}");
        if !self.checking.insert(key.clone()) {
            return;
        }
        self.publish(engine);
        let (me, bridge) = (self.me.clone(), self.bridge);
        self.mc.call(
            environment,
            "plugins.compile",
            json!({"id": id}),
            Box::new(move |engine, result| {
                me.run(engine, |c, engine| {
                    c.checking.remove(&key);
                    c.publish(engine);
                });
                let Err(error) = result else { return };
                bridge.defer(engine, move |engine| {
                    controller::with::<Toasts, _>(engine, |toasts, engine| {
                        toasts.error(
                            engine,
                            "The plugin's code could not be checked",
                            &error.message,
                        );
                    });
                });
            }),
        );
    }

    fn request(&self, environment: &str, method: &str, input: Json, failed: &'static str) {
        let bridge = self.bridge;
        self.mc.call(
            environment,
            method,
            input,
            Box::new(move |engine, result| {
                let Err(error) = result else { return };
                bridge.defer(engine, move |engine| {
                    controller::with::<Toasts, _>(engine, |toasts, engine| {
                        toasts.error(engine, failed, &error.message);
                    });
                });
            }),
        );
    }
}

#[cfg(test)]
mod follows_prop {
    use std::collections::BTreeSet;

    use proptest::prelude::*;

    use super::Follows;

    const POOL: [&str; 3] = ["a", "b", "c"];

    #[derive(Clone, Debug)]
    enum Op {
        /// The environments online now.
        Online(Vec<bool>),
        /// The cluster has news of its members.
        News,
        /// The MC refuses an environment's current shape.
        Refuse(usize),
        /// A refusal of a shape that has since been replaced.
        RefuseStale(usize),
    }

    fn op() -> impl Strategy<Value = Op> {
        prop_oneof![
            proptest::collection::vec(any::<bool>(), 3).prop_map(Op::Online),
            Just(Op::News),
            (0usize..3).prop_map(Op::Refuse),
            (0usize..3).prop_map(Op::RefuseStale),
        ]
    }

    /// What `McPlugin::follow` does with them: drops what left, asks for
    /// what is wanted (each shape's id is its ask).
    fn step(
        follows: &mut Follows<u64>,
        online: &[String],
        roster: u64,
        dropped: &mut BTreeSet<u64>,
        issued: &mut Vec<(String, u64)>,
    ) -> Vec<String> {
        for (_, id) in follows.leave(online) {
            dropped.insert(id);
        }
        let wanted = follows.wanted(online, roster);
        for environment in wanted.clone() {
            let ask = follows.next_ask();
            issued.push((environment.clone(), ask));
            follows.ask(environment, ask, roster, ask);
        }
        wanted
    }

    proptest! {
        // Whatever the order of members coming and going, news of them and
        // the MC's refusals: each online environment is followed, or was
        // refused since the last news, and only a refused one waits; each is
        // asked for once per news at most.
        #[test]
        fn every_online_environment_is_followed_or_waits_for_news(
            ops in proptest::collection::vec(op(), 0..60)
        ) {
            let mut follows: Follows<u64> = Follows::default();
            let mut online: Vec<String> = POOL.iter().map(|e| (*e).to_owned()).collect();
            let mut roster = 0u64;
            let mut dropped: BTreeSet<u64> = BTreeSet::new();
            let mut issued: Vec<(String, u64)> = Vec::new();
            let mut refused: BTreeSet<u64> = BTreeSet::new();
            step(&mut follows, &online, roster, &mut dropped, &mut issued);
            for op in ops {
                let before: Vec<(String, u64)> = follows
                    .asked
                    .iter()
                    .map(|(e, (id, _, _))| (e.clone(), *id))
                    .collect();
                let mut changed = false;
                match op {
                    Op::Online(flags) => {
                        let next: Vec<String> = POOL
                            .iter()
                            .zip(flags)
                            .filter(|(_, on)| *on)
                            .map(|(e, _)| (*e).to_owned())
                            .collect();
                        changed = next != online;
                        online = next;
                    }
                    Op::News => {
                        roster += 1;
                        changed = true;
                    }
                    Op::Refuse(i) => {
                        let ask = follows.asked.get(POOL[i]).map(|(_, _, ask)| *ask);
                        if let Some(ask) = ask {
                            let id = follows.refuse(POOL[i], ask);
                            prop_assert_eq!(id, Some(ask));
                            refused.insert(ask);
                            changed = true;
                        }
                    }
                    Op::RefuseStale(i) => {
                        let stale = follows.asked.get(POOL[i]).map(|(_, _, ask)| *ask).unwrap_or(1) - 1;
                        prop_assert_eq!(follows.refuse(POOL[i], stale), None);
                        let after: Vec<(String, u64)> = follows
                            .asked
                            .iter()
                            .map(|(e, (id, _, _))| (e.clone(), *id))
                            .collect();
                        prop_assert_eq!(&after, &before);
                    }
                }
                let wanted = step(&mut follows, &online, roster, &mut dropped, &mut issued);
                if !changed {
                    prop_assert!(wanted.is_empty(), "asked again with nothing new: {:?}", wanted);
                }
                for environment in POOL {
                    let is_online = online.iter().any(|e| e == environment);
                    let asked = follows.asked.contains_key(environment);
                    let refused = follows.refused.get(environment).copied();
                    prop_assert!(!(asked && refused.is_some()), "{} both asked and refused", environment);
                    if is_online {
                        prop_assert!(
                            asked || refused == Some(roster),
                            "{} is online but neither followed nor waiting for news", environment
                        );
                    } else {
                        prop_assert!(!asked && refused.is_none(), "{} is offline but kept", environment);
                    }
                }
                // What is followed now was never dropped.
                for (id, _, _) in follows.asked.values() {
                    prop_assert!(!dropped.contains(id));
                }
                // A listing heard on a shape dropped or refused is not news;
                // one on the shape followed now is.
                for (environment, ask) in &issued {
                    let gone = dropped.contains(ask) || refused.contains(ask);
                    prop_assert_eq!(
                        follows.current(environment, *ask),
                        !gone,
                        "{} asked as {}", environment, ask
                    );
                }
            }
        }
    }
}
