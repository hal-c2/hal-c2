//! `--load`: an MC that keeps the shell busy the way a working day does, so
//! an audit judges, and a picture shows, the shell loaded rather than empty.
//! What it says is [`Day`]'s: threads in every state, a machine that is
//! down, a timeline for a thread that is opened, pull requests, and data for
//! the plugins. The plugins are the checkout's own, each that has anything
//! to show. Every [`TICK`] of the engine's clock a few threads move along and
//! the code-review plugin publishes its reviews again.
//!
//! The news is made from the tick's number and runs on the engine's clock,
//! so the load is the same on every run and on every machine; it ends when
//! the run stops letting time pass.
//!
//! `--load=new` is the same MC on a computer nobody has used yet
//! ([`Load::New`]), where the first-run wizard shows.

use std::cell::{Cell, RefCell};
use std::path::{Component, Path, PathBuf};
use std::rc::Rc;
use std::time::Duration;

use ljos::prelude::Engine;
use serde_json::json;

pub use super::day::ENVIRONMENT;
use super::day::{self, Day};
use crate::json::Json;
use crate::mc::{Mc, McError, OnFrame, OnReady, Reply, Resume, SubId};
use crate::schedule;

/// The origin the shell is given for it; nothing is opened there.
pub const ORIGIN: &str = "http://audit.invalid";
/// How often the MC has news.
const TICK: Duration = Duration::from_millis(250);

/// Whether `plugins.file` may serve `path`: only a path of plain names, so
/// it stays under the plugin's directory (an absolute path would replace
/// it in `Path::join`, and `..` would walk out of it).
fn servable(path: &str) -> bool {
    let mut parts = Path::new(path).components().peekable();
    parts.peek().is_some() && parts.all(|part| matches!(part, Component::Normal(_)))
}

/// Reads and parses a plugin's manifest in `dir`; the raw text is kept
/// for [`revision_for`].
fn load_manifest(dir: &Path) -> Result<(String, Json), String> {
    let file = dir.join("plugin.json");
    let text = std::fs::read_to_string(&file)
        .map_err(|e| format!("the audit's plugin manifest {}: {e}", file.display()))?;
    let manifest = serde_json::from_str(&text)
        .map_err(|e| format!("the audit's plugin manifest {}: {e}", file.display()))?;
    Ok((text, manifest))
}

/// The plugin files the shell asks for, from its manifest: what
/// `mc_plugin::fetch` requests for a running plugin.
fn served_paths(manifest: &Json) -> Vec<String> {
    let contributes = &manifest["contributes"];
    let mut paths: Vec<String> = [
        manifest["icon"].as_str(),
        contributes["settingsPage"].as_str(),
    ]
    .into_iter()
    .flatten()
    .map(str::to_owned)
    .collect();
    for page in contributes["pages"].as_array().into_iter().flatten() {
        if let Some(qml) = page["qml"].as_str() {
            paths.push(qml.to_owned());
        }
    }
    for kind in contributes["threadKinds"].as_array().into_iter().flatten() {
        for field in ["rowMark", "header"] {
            if let Some(qml) = kind[field].as_str() {
                paths.push(qml.to_owned());
            }
        }
    }
    for slot in contributes["slots"].as_array().into_iter().flatten() {
        if let Some(qml) = slot["qml"].as_str() {
            paths.push(qml.to_owned());
        }
    }
    paths.sort();
    paths.dedup();
    paths
}

/// The revision the plugin is served at: made of the manifest and the
/// served files' contents, so an edit between runs is a new revision and
/// `McPlugin::fetch` does not reuse the files a run with the same home
/// kept for the old one.
fn revision_for(manifest: &str, files: &[(String, Vec<u8>)]) -> String {
    use sha2::Digest as _;
    let mut hash = sha2::Sha256::new();
    hash.update(manifest.as_bytes());
    for (path, bytes) in files {
        hash.update(path.as_bytes());
        hash.update([0]);
        hash.update(bytes);
        hash.update([0]);
    }
    let digest = hash.finalize();
    let hex: String = digest.iter().take(8).map(|b| format!("{b:02x}")).collect();
    format!("audit-{hex}")
}

/// A plugin of the checkout's, as the MC runs it.
struct Plugin {
    dir: PathBuf,
    id: String,
    manifest: Json,
    /// The revision it is served at, in the `plugins` frame and every
    /// `plugins.file` reply: [`revision_for`] of what is served.
    revision: String,
}

impl Plugin {
    /// The plugin in `dir`, or none when it has nothing the shell draws but
    /// an icon.
    fn read(dir: PathBuf) -> Result<Option<Plugin>, String> {
        let (text, manifest) = load_manifest(&dir)?;
        let paths = served_paths(&manifest);
        if !paths.iter().any(|p| manifest["icon"] != p.as_str()) {
            return Ok(None);
        }
        let mut files = Vec::new();
        for path in paths {
            if !servable(&path) {
                return Err(format!(
                    "{} names {path}, which the audit's MC may not serve",
                    dir.join("plugin.json").display()
                ));
            }
            let file = dir.join(&path);
            let bytes = std::fs::read(&file)
                .map_err(|e| format!("the audit's plugin file {}: {e}", file.display()))?;
            files.push((path, bytes));
        }
        Ok(Some(Plugin {
            id: manifest["id"].as_str().unwrap_or_default().to_owned(),
            revision: revision_for(&text, &files),
            dir,
            manifest,
        }))
    }

    /// Every plugin under `root` with something to draw, by name.
    fn all(root: &Path) -> Result<Vec<Plugin>, String> {
        let entries = std::fs::read_dir(root)
            .map_err(|e| format!("the audit's plugins {}: {e}", root.display()))?;
        let mut dirs: Vec<PathBuf> = entries
            .filter_map(|e| Some(e.ok()?.path()))
            .filter(|dir| dir.join("plugin.json").is_file())
            .collect();
        dirs.sort();
        dirs.into_iter()
            .filter_map(|dir| Plugin::read(dir).transpose())
            .collect()
    }

    /// Its entry in the `plugins` frame.
    fn listed(&self) -> Json {
        let m = &self.manifest;
        json!({
            "id": self.id,
            "name": m["name"],
            "version": m["version"],
            "revision": self.revision,
            "status": "running",
            "icon": m["icon"],
            "contributes": m["contributes"],
            "settings": m["settings"],
        })
    }

    /// The `plugins.file` reply for `path`.
    fn file(&self, path: &str) -> Result<Json, McError> {
        if !servable(path) {
            return Err(McError::new("no such file"));
        }
        let bytes =
            std::fs::read(self.dir.join(path)).map_err(|e| McError::new(format!("{path}: {e}")))?;
        Ok(match String::from_utf8(bytes) {
            Ok(text) => json!({"revision": self.revision, "content": text}),
            Err(e) => json!({
                "revision": self.revision,
                "encoding": "base64",
                "content": base64::Engine::encode(
                    &base64::engine::general_purpose::STANDARD,
                    e.into_bytes()
                ),
            }),
        })
    }
}

/// How much the MC has to say.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Load {
    /// `--load`: a working day.
    Busy,
    /// `--load=new`: no project yet and no news, only what the wizard asks.
    New,
}

impl Load {
    /// The load `--load=NAME` names, or `--load` with no name.
    pub fn named(name: Option<&str>) -> Result<Load, String> {
        match name {
            None => Ok(Load::Busy),
            Some("new") => Ok(Load::New),
            Some(other) => Err(format!("--load={other}: it is --load or --load=new")),
        }
    }
}

struct Subscription {
    id: SubId,
    shape: Json,
    on_frame: Rc<RefCell<OnFrame>>,
}

/// Work the loaded clock runs after each tick's frames ([`Loaded::on_tick`]).
type TickWork = dyn Fn(&Engine);

/// The loaded MC; [`Loaded::start`] after the shell starts.
pub struct Loaded {
    load: Load,
    plugins: Vec<Plugin>,
    /// The day it tells of, up to the shell's clock at [`Loaded::start`].
    day: Cell<Day>,
    next: Cell<u64>,
    tick: Cell<usize>,
    subscriptions: RefCell<Vec<Subscription>>,
    /// Subscriptions that have not had their first frame.
    fresh: RefCell<Vec<SubId>>,
    replies: RefCell<Vec<(Reply, Result<Json, McError>)>>,
    /// Run on every tick after the tick's frames, for work the picture
    /// has no frame loop for (the caller drains the shell's cache).
    after_tick: RefCell<Option<Rc<TickWork>>>,
}

impl Loaded {
    pub fn new(load: Load) -> Result<Rc<Loaded>, String> {
        let plugins =
            Plugin::all(&PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../plugins"))?;
        Ok(Rc::new(Loaded::with(load, plugins)))
    }

    fn with(load: Load, plugins: Vec<Plugin>) -> Loaded {
        Loaded {
            load,
            plugins,
            day: Cell::new(Day::new(0)),
            next: Cell::new(0),
            tick: Cell::new(0),
            subscriptions: RefCell::default(),
            fresh: RefCell::default(),
            replies: RefCell::default(),
            after_tick: RefCell::default(),
        }
    }

    /// Runs `f` on every tick, after the tick's frames have been
    /// delivered and before what it set off is.
    pub fn on_tick(&self, f: impl Fn(&Engine) + 'static) {
        *self.after_tick.borrow_mut() = Some(Rc::new(f));
    }

    /// Answers what was asked and sends what was subscribed, until nothing
    /// more is; then has news every [`TICK`].
    pub fn start(self: &Rc<Self>, engine: &Engine) {
        self.day
            .set(Day::new(crate::controllers::sidebar::now_ms(engine)));
        self.deliver(engine);
        self.schedule(engine);
    }

    fn schedule(self: &Rc<Self>, engine: &Engine) {
        let me = Rc::downgrade(self);
        schedule::after(engine, "audit-load", None, TICK, move |engine| {
            let Some(me) = me.upgrade() else {
                return;
            };
            me.tick.set(me.tick.get() + 1);
            // First frames and queued answers before the news, so a
            // subscription opened since the last tick is never sent a
            // delta for a snapshot it has not had.
            me.deliver(engine);
            me.news(engine);
            me.deliver(engine);
            if let Some(after) = me.after_tick.borrow().clone() {
                after(engine);
                me.deliver(engine);
            }
            me.schedule(engine);
        });
    }

    /// What a new subscription is sent before any news.
    fn first_frames(&self, shape: &Json) -> Vec<Json> {
        let tick = self.tick.get();
        let day = self.day.get();
        let here = shape["environment"] == ENVIRONMENT;
        let new = self.load == Load::New;
        let word = |name: &str| shape[name].as_str().unwrap_or_default();
        match word("type") {
            "stream" if here => day.timeline(word("stream")),
            "shell" if new => vec![day.new_shell()],
            "shell" => vec![day.shell(tick)],
            "config" if here => {
                let config = if new { day.new_config() } else { day.config() };
                vec![config, json!({"t": "config.themes", "themes": []})]
            }
            "plugins" => {
                let plugins: Vec<Json> = self.plugins.iter().map(Plugin::listed).collect();
                vec![json!({"t": "plugins", "plugins": plugins})]
            }
            "plugin" if !new => day
                .topic(word("id"), word("topic"), tick)
                .map(|value| json!({"t": "plugin", "value": value}))
                .into_iter()
                .collect(),
            _ => Vec::new(),
        }
    }

    /// The tick's news: a few threads moved along, and the reviews again.
    fn news(&self, engine: &Engine) {
        if self.load == Load::New {
            return;
        }
        let tick = self.tick.get();
        let moved = self.day.get().moved(tick);
        self.send(engine, |shape| shape["type"] == "shell", &moved);
        let reviews = json!({"t": "plugin", "value": day::review_threads(tick)});
        self.send(
            engine,
            |shape| {
                shape["type"] == "plugin"
                    && shape["id"] == "code-review"
                    && shape["topic"] == "threads"
            },
            &reviews,
        );
    }

    fn send(&self, engine: &Engine, to: impl Fn(&Json) -> bool, frame: &Json) {
        let Json::Object(frame) = frame else {
            return;
        };
        let handlers: Vec<_> = self
            .subscriptions
            .borrow()
            .iter()
            .filter(|s| to(&s.shape))
            .map(|s| (s.id, s.on_frame.clone()))
            .collect();
        for (id, handler) in handlers {
            // An earlier handler may have unsubscribed this one:
            // `Mc::unsubscribe` promises it no further frame.
            if self.subscriptions.borrow().iter().any(|s| s.id == id) {
                (handler.borrow_mut())(engine, frame);
            }
        }
    }

    /// Answers the calls and the new subscriptions, and what they set off.
    pub fn deliver(&self, engine: &Engine) {
        loop {
            let replies = std::mem::take(&mut *self.replies.borrow_mut());
            let fresh = std::mem::take(&mut *self.fresh.borrow_mut());
            if replies.is_empty() && fresh.is_empty() {
                return;
            }
            for (reply, result) in replies {
                reply(engine, result);
            }
            for id in fresh {
                let found = self
                    .subscriptions
                    .borrow()
                    .iter()
                    .find(|s| s.id == id)
                    .map(|s| (s.shape.clone(), s.on_frame.clone()));
                let Some((shape, handler)) = found else {
                    continue;
                };
                for frame in self.first_frames(&shape) {
                    // An earlier frame's handler may have unsubscribed it.
                    if !self.subscriptions.borrow().iter().any(|s| s.id == id) {
                        break;
                    }
                    if let Json::Object(frame) = frame {
                        (handler.borrow_mut())(engine, &frame);
                    }
                }
            }
        }
    }

    fn answer(&self, method: &str, payload: &Json) -> Result<Json, McError> {
        if method == "plugins.file" {
            return self
                .plugins
                .iter()
                .find(|p| payload["id"] == p.id.as_str())
                .ok_or_else(|| McError::new("no such plugin"))?
                .file(payload["path"].as_str().unwrap_or_default());
        }
        // The rest of the MC is not served: what asks gets what it gets with
        // no MC.
        self.day
            .get()
            .answer(method)
            .ok_or_else(|| McError::new("not served by the audit's MC"))
    }
}

impl Mc for Loaded {
    fn is_ready(&self) -> bool {
        true
    }

    fn environment(&self) -> String {
        ENVIRONMENT.into()
    }

    fn call(&self, _: &str, method: &str, payload: Json, reply: Reply) {
        let result = self.answer(method, &payload);
        self.replies.borrow_mut().push((reply, result));
    }

    fn subscribe(&self, shape: Json, on_frame: OnFrame, _: Option<Resume>) -> SubId {
        self.next.set(self.next.get() + 1);
        let id = SubId(self.next.get());
        self.subscriptions.borrow_mut().push(Subscription {
            id,
            shape,
            on_frame: Rc::new(RefCell::new(on_frame)),
        });
        self.fresh.borrow_mut().push(id);
        id
    }

    fn unsubscribe(&self, id: SubId) {
        self.subscriptions.borrow_mut().retain(|s| s.id != id);
        self.fresh.borrow_mut().retain(|fresh| *fresh != id);
    }

    fn more(&self, _: SubId, _: u32) {}

    fn on_ready_changed(&self, _: OnReady) {}

    /// The phone opens the MC its pairing names, which is this one.
    fn open(&self, _: &str, _: &str) -> Result<(), String> {
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn loaded() -> Rc<Loaded> {
        Rc::new(Loaded::with(Load::Busy, Vec::new()))
    }

    #[test]
    fn a_load_is_named_or_refused() {
        assert_eq!(Load::named(None), Ok(Load::Busy));
        assert_eq!(Load::named(Some("new")), Ok(Load::New));
        assert!(Load::named(Some("empty")).is_err());
    }

    /// What the wizard needs to be shown at all, and to go past its first step.
    #[test]
    fn a_new_computer_is_up_with_nothing_on_it_and_has_no_news() {
        let engine = ljos::engine();
        let mut window = ljos::testing::TestWindow::new(&engine, 100.0, 100.0);
        let mc = Rc::new(Loaded::with(Load::New, Vec::new()));
        mc.start(&engine);
        let seen = Rc::new(RefCell::new(Vec::new()));
        let record = seen.clone();
        mc.subscribe(
            json!({"type": "shell"}),
            Box::new(move |_, frame| record.borrow_mut().push(Json::Object(frame.clone()))),
            None,
        );
        window.advance(1000).unwrap();
        let seen = seen.borrow();
        assert_eq!(seen.len(), 1);
        assert_eq!(seen[0]["rows"], json!([]));
        assert_eq!(seen[0]["mcs"].as_array().map(Vec::len), Some(1));
        assert_eq!(seen[0]["mcs"][0]["online"], true);
        let found = mc.answer("agentSessions.scan", &json!({})).ok();
        assert_eq!(
            found.and_then(|f| f["candidates"].as_array().map(Vec::len)),
            Some(4)
        );
    }

    #[test]
    fn only_plain_names_are_served() {
        assert!(servable("ui/ReviewHeader.qml"));
        assert!(servable("plugin.json"));
        assert!(!servable("/etc/passwd"));
        assert!(!servable("../plugin.json"));
        assert!(!servable("ui/../../plugin.json"));
        assert!(!servable("./ui/ReviewHeader.qml"));
        assert!(!servable(""));
    }

    #[test]
    fn reviews_carry_the_plugins_flat_fields() {
        let reviews = day::review_threads(0);
        let review = &reviews["t0"];
        assert_eq!(review["number"], 1000);
        assert_eq!(review["url"], "https://example.invalid/pr/1000");
        assert_eq!(review["key"], "audit-org/audit-repo#1000");
        assert!(review.get("pullRequest").is_none());
    }

    #[test]
    fn the_revision_is_made_of_what_is_served() {
        let files = vec![("ui/ReviewHeader.qml".to_owned(), b"one".to_vec())];
        let revision = revision_for("{}", &files);
        assert_eq!(revision, revision_for("{}", &files));
        let edited = vec![("ui/ReviewHeader.qml".to_owned(), b"two".to_vec())];
        assert_ne!(revision, revision_for("{}", &edited));
        assert_ne!(revision, revision_for("{\"name\":1}", &files));
    }

    #[test]
    fn a_missing_manifest_fails_setup() {
        assert!(load_manifest(Path::new("no-such-plugin-dir")).is_err());
    }

    #[test]
    fn a_handler_unsubscribed_by_an_earlier_one_gets_no_frame() {
        let engine = ljos::engine();
        let mc = loaded();
        let second = Rc::new(Cell::new(None::<SubId>));
        let seen = Rc::new(Cell::new(0usize));
        let weak = Rc::downgrade(&mc);
        let cell = second.clone();
        mc.subscribe(
            json!({"type": "shell"}),
            Box::new(move |_, _| {
                if let (Some(mc), Some(id)) = (weak.upgrade(), cell.get()) {
                    mc.unsubscribe(id);
                }
            }),
            None,
        );
        let count = seen.clone();
        let id = mc.subscribe(
            json!({"type": "shell"}),
            Box::new(move |_, _| count.set(count.get() + 1)),
            None,
        );
        second.set(Some(id));
        mc.send(
            &engine,
            |shape| shape["type"] == "shell",
            &json!({"t": "shell.rows"}),
        );
        assert_eq!(seen.get(), 0);
    }

    #[test]
    fn an_opened_thread_loads() {
        use crate::thread_view::timeline::Timeline;

        let engine = ljos::engine();
        let mc = loaded();
        let opened = Rc::new(RefCell::new(Timeline::new("env-audit:t7")));
        let frames = opened.clone();
        // The shape `ThreadStore::follow` subscribes with.
        mc.subscribe(
            json!({
                "type": "stream", "environment": ENVIRONMENT, "stream": "t7",
                "kinds": Timeline::stream_kinds(),
            }),
            Box::new(move |_, frame| frames.borrow_mut().receive(frame)),
            None,
        );
        assert_eq!(opened.borrow().status(), "loading");
        mc.deliver(&engine);
        assert_eq!(opened.borrow().status(), "live");
        assert!(opened.borrow().row_count() >= 2);
    }

    #[test]
    fn a_stream_unsubscribed_at_its_snapshot_gets_no_live() {
        let engine = ljos::engine();
        let mc = loaded();
        let own = Rc::new(Cell::new(None::<SubId>));
        let seen = Rc::new(RefCell::new(Vec::new()));
        let (weak, cell, record) = (Rc::downgrade(&mc), own.clone(), seen.clone());
        let id = mc.subscribe(
            json!({"type": "stream", "environment": ENVIRONMENT, "stream": "t7"}),
            Box::new(move |_, frame| {
                record.borrow_mut().push(frame["t"].clone());
                if let (Some(mc), Some(id)) = (weak.upgrade(), cell.get()) {
                    mc.unsubscribe(id);
                }
            }),
            None,
        );
        own.set(Some(id));
        mc.deliver(&engine);
        assert_eq!(*seen.borrow(), ["snapshot"]);
    }

    #[test]
    fn a_fresh_subscription_gets_its_first_frame_before_the_news() {
        let engine = ljos::engine();
        let mut window = ljos::testing::TestWindow::new(&engine, 100.0, 100.0);
        let mc = loaded();
        mc.start(&engine);
        let seen = Rc::new(RefCell::new(Vec::new()));
        let record = seen.clone();
        mc.subscribe(
            json!({"type": "shell"}),
            Box::new(move |_, frame| {
                record
                    .borrow_mut()
                    .push(frame["t"].as_str().unwrap_or_default().to_owned());
            }),
            None,
        );
        window.advance(250).unwrap();
        assert_eq!(*seen.borrow(), ["shell", "shell.rows"]);
    }
}
