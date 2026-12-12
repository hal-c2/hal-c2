//! The whole phone as its main builds it, over a home the test owns, and
//! the MCs its pairing links name: two that answer a token exchange as
//! the test scripts it (at once, held until released, or dropped) and one
//! nothing answers at. Shared by the pairing parity tests, as mobile-qt's
//! tst_Pairing and tst_PairingProp shared PairableMc.
//!
//! The exchange is the phone's own seam (`pairing::set_exchange`); the
//! sockets the shell opens to these origins find nothing listening, which
//! is as much connection as pairing needs: what is asserted is which
//! environment the client is open for.

#![allow(dead_code)]

pub mod live;

use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::{Arc, Condvar, Mutex, mpsc};
use std::time::{Duration, Instant};

use hal_c2_mc::pairing::{Link, Outcome, Pairing as Exchanged};
use hal_c2_mobile::pairing::{self, Environment, Exchange};
use hal_c2_shell::Launch;
use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::controller as shell_controller;
use hal_c2_shell::controllers::saved_environments::SavedEnvironments;
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::{Connection, Mc};
use hal_c2_shell::saved_environments::{
    EnvironmentCatalog, FILE, MemorySecretStore, SavedEnvironment,
};
use hal_c2_shell::store::{self, Client};
use hal_c2_shell::streams::Pump;
use ljos::prelude::Platform;
use ljos::{App, Engine};

/// How long anything may take before it counts as never coming. A bound
/// on failure, never a wait that passing depends on.
pub const PATIENCE: Duration = Duration::from_secs(20);
/// How long a held exchange waits for its answer before giving up.
const HELD_PATIENCE: Duration = Duration::from_secs(60);

/// The MCs a link can name: `a` and `b` answer the exchange as scripted,
/// `DEAD` is an address nothing answers at.
pub const MCS: usize = 2;
pub const NAMES: [&str; MCS] = ["a", "b"];
pub const LABELS: [&str; MCS] = ["Mac A", "Mac B"];
pub const ORIGINS: [&str; MCS] = ["http://127.0.0.1:11", "http://127.0.0.1:12"];
pub const DEAD: &str = "http://127.0.0.1:13";

/// How an MC takes a token: answers at once, keeps the request waiting
/// (`World::release` answers it later), or drops the connection.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum How {
    Answer,
    Hold,
    Drop,
}

/// One exchange an MC keeps waiting.
struct Gate {
    /// `Some(dropped)` once the MC answered it.
    answer: Mutex<Option<bool>>,
    arrived: Condvar,
}

struct Held {
    token: String,
    gate: Arc<Gate>,
}

#[derive(Default)]
struct Mc_ {
    unspent: Vec<String>,
    sold: usize,
    held: Vec<Held>,
}

struct Inner {
    mcs: [Mc_; MCS],
    how: [How; MCS],
    /// The exchanges that began, by token.
    asked: Vec<(usize, String)>,
}

/// The MCs, as the exchange the phone spends its links on sees them.
#[derive(Clone)]
pub struct World(Arc<(Mutex<Inner>, Condvar)>);

impl World {
    pub fn new() -> World {
        World(Arc::new((
            Mutex::new(Inner {
                mcs: Default::default(),
                how: [How::Answer; MCS],
                asked: Vec::new(),
            }),
            Condvar::new(),
        )))
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Inner> {
        self.0.0.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Gives `token` out at `mc`: a link naming it can be spent once.
    pub fn issue(&self, mc: usize, token: &str) {
        self.lock().mcs[mc].unspent.push(token.to_owned());
    }

    pub fn how(&self, mc: usize, how: How) {
        self.lock().how[mc] = how;
    }

    pub fn sold(&self, mc: usize) -> usize {
        self.lock().mcs[mc].sold
    }

    pub fn held(&self, mc: usize) -> usize {
        self.lock().mcs[mc].held.len()
    }

    pub fn held_all(&self) -> usize {
        self.lock().mcs.iter().map(|mc| mc.held.len()).sum()
    }

    /// The tokens exchanges were begun with, in order, and where.
    pub fn asked(&self) -> Vec<(usize, String)> {
        self.lock().asked.clone()
    }

    /// The token of the `nth` exchange `mc` holds.
    pub fn held_token(&self, mc: usize, nth: usize) -> Option<String> {
        self.lock().mcs[mc].held.get(nth).map(|h| h.token.clone())
    }

    /// Answers the `nth` exchange `mc` holds, or drops it.
    pub fn release(&self, mc: usize, nth: usize, drop: bool) {
        let held = self.lock().mcs[mc].held.remove(nth);
        *held.gate.answer.lock().unwrap_or_else(|e| e.into_inner()) = Some(drop);
        held.gate.arrived.notify_all();
    }

    /// Lets every held exchange go, unanswered.
    pub fn drop_all(&self) {
        for mc in 0..MCS {
            while self.held(mc) > 0 {
                self.release(mc, 0, true);
            }
        }
    }

    /// Waits, on the MC's own signal, until it holds more than `than`.
    pub fn wait_held(&self, mc: usize, than: usize) -> bool {
        let deadline = Instant::now() + PATIENCE;
        let mut inner = self.lock();
        while inner.mcs[mc].held.len() <= than {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return false;
            }
            inner = self
                .0
                .1
                .wait_timeout(inner, left)
                .unwrap_or_else(|e| e.into_inner())
                .0;
        }
        true
    }

    /// The exchange the phone spends its links with.
    pub fn exchange(&self) -> Exchange {
        let world = self.clone();
        Arc::new(move |link: &Link, _| world.exchanged(link))
    }

    fn exchanged(&self, link: &Link) -> Exchanged {
        let origin = link
            .origins
            .first()
            .map(|origin| origin.trim_end_matches('/').to_owned())
            .unwrap_or_default();
        let Some(mc) = ORIGINS.iter().position(|known| *known == origin) else {
            return unreachable(&origin);
        };
        let gate = {
            let mut inner = self.lock();
            inner.asked.push((mc, link.token.clone()));
            match inner.how[mc] {
                How::Drop => return unreachable(&origin),
                How::Answer => None,
                How::Hold => {
                    let gate = Arc::new(Gate {
                        answer: Mutex::new(None),
                        arrived: Condvar::new(),
                    });
                    inner.mcs[mc].held.push(Held {
                        token: link.token.clone(),
                        gate: gate.clone(),
                    });
                    self.0.1.notify_all();
                    Some(gate)
                }
            }
        };
        if let Some(gate) = gate {
            // A test that unwinds before releasing never answers; the
            // deadline lets the worker go as an unreachable MC.
            let deadline = Instant::now() + HELD_PATIENCE;
            let mut answer = gate.answer.lock().unwrap_or_else(|e| e.into_inner());
            while answer.is_none() {
                let left = deadline.saturating_duration_since(Instant::now());
                if left.is_zero() {
                    return unreachable(&origin);
                }
                answer = gate
                    .arrived
                    .wait_timeout(answer, left)
                    .unwrap_or_else(|e| e.into_inner())
                    .0;
            }
            if *answer == Some(true) {
                return unreachable(&origin);
            }
        }
        // /oauth/token: a token it gave out buys a session, once.
        let mut inner = self.lock();
        let Some(at) = inner.mcs[mc].unspent.iter().position(|t| *t == link.token) else {
            return Exchanged {
                outcome: Outcome::Refused,
                origin: ORIGINS[mc].into(),
                token: String::new(),
                descriptor: Default::default(),
                expires_at: None,
            };
        };
        inner.mcs[mc].unspent.remove(at);
        inner.mcs[mc].sold += 1;
        let mut descriptor = serde_json::Map::new();
        descriptor.insert("environmentId".into(), format!("env-{}", NAMES[mc]).into());
        descriptor.insert("label".into(), LABELS[mc].into());
        Exchanged {
            outcome: Outcome::Paired,
            origin: ORIGINS[mc].into(),
            token: session_of(mc, inner.mcs[mc].sold),
            descriptor,
            expires_at: None,
        }
    }
}

/// The session the MC's `sold`th exchange bought.
pub fn session_of(mc: usize, sold: usize) -> String {
    format!("session-{}-{sold}", NAMES[mc])
}

fn unreachable(origin: &str) -> Exchanged {
    Exchanged {
        outcome: Outcome::Unreachable,
        origin: origin.into(),
        token: String::new(),
        descriptor: Default::default(),
        expires_at: None,
    }
}

/// What the device keeps: its folders, and the credentials of the
/// environments beside the first, which a phone's own storage keeps across
/// restarts.
pub struct Home {
    pub dir: tempfile::TempDir,
    pub secrets: Rc<MemorySecretStore>,
}

impl Home {
    pub fn new() -> Home {
        let dir = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).expect("a home for the phone");
        std::fs::create_dir_all(dir.path().join("data")).expect("its data");
        Home {
            dir,
            secrets: Rc::new(MemorySecretStore::default()),
        }
    }

    pub fn data(&self) -> PathBuf {
        self.dir.path().join("data")
    }

    /// The shell's own environment, as the device keeps it.
    pub fn pairing(&self) -> PathBuf {
        self.data().join("pairing.json")
    }

    /// Keeps `own` as the shell's own environment.
    pub fn keep(&self, own: &Environment) {
        assert!(pairing::save(&self.pairing(), own), "its session was kept");
    }

    /// Lists `id` beside the shell's own, on `session`.
    pub fn list(&self, id: &str, label: &str, origin: &str, session: &str) {
        let mut catalog = EnvironmentCatalog::open(&self.data().join(FILE), self.secrets.clone());
        catalog
            .save(
                SavedEnvironment {
                    id: id.into(),
                    label: label.into(),
                    origin: origin.into(),
                    expires_at: String::new(),
                },
                session,
            )
            .expect("listed");
    }

    /// Whether the device's storage takes writes.
    pub fn writable(&self, writable: bool) {
        use std::os::unix::fs::PermissionsExt;
        std::fs::create_dir_all(self.data()).expect("its data");
        let mode = if writable { 0o700 } else { 0o500 };
        std::fs::set_permissions(self.data(), std::fs::Permissions::from_mode(mode))
            .expect("its mode");
    }
}

/// The phone started over what the device kept.
pub struct Phone {
    pub engine: Engine,
    pub streams: Pump,
    pub connection: Rc<Connection>,
    pub path: PathBuf,
    pub data: PathBuf,
    cache: PathBuf,
    secrets: Rc<MemorySecretStore>,
    /// The promises pending at rest.
    base: usize,
}

impl Phone {
    pub fn start(name: &str, home: &Home, exchange: Exchange) -> Phone {
        let engine = App::new(name)
            .register(hal_c2_mobile::register)
            .source(hal_c2_mobile::pack())
            .root("Main")
            .build_engine();
        let data = home.data();
        hal_c2_shell::controllers::saved_environments::set_secret_store(
            &engine,
            home.secrets.clone(),
        );
        hal_c2_shell::controllers::saved_environments::set_data_dir(&engine, Some(data.clone()));
        let (woken, _wakes) = mpsc::channel();
        let mut streams = Pump::new(move || {
            let _ = woken.send(());
        });
        let wired = hal_c2_shell::streams::wire(&engine, &mut streams);
        let connection = Connection::spawn(&wired.mc);
        let launch = Launch {
            config_dir: Some(home.dir.path().join("config")),
            cache_dir: Some(home.dir.path().join("cache")),
            data_dir: Some(data.clone()),
            state_dir: Some(home.dir.path().join("state")),
            ..Launch::default()
        };
        pairing::set_exchange(&engine, exchange);
        hal_c2_mobile::install(&engine, launch.data_dir.clone(), launch.config_dir.clone());
        hal_c2_shell::start_with(
            &engine,
            &launch,
            connection.clone() as Rc<dyn Mc>,
            hal_c2_mobile::registrations(),
        );
        // An in-app pairing and a refused session name this device
        // (start_shell does the same).
        hal_c2_shell::controller::with::<
            hal_c2_shell::controllers::connection_health::ConnectionHealth,
            _,
        >(&engine, |health, _| {
            health.set_pairing_client(hal_c2_mobile::device())
        });
        hal_c2_mobile::start(&engine);
        streams.pump(&engine);
        Platform::of(&engine).finish(&engine);
        streams.pump(&engine);
        let base = Platform::of(&engine).pending();
        Phone {
            engine,
            streams,
            connection,
            path: home.pairing(),
            data,
            cache: home.dir.path().join("cache"),
            secrets: home.secrets.clone(),
            base,
        }
    }

    pub fn dispatch(&mut self, action: &str, payload: Json) {
        Bridge::of(&self.engine).dispatch(&self.engine, action, payload);
        self.streams.pump(&self.engine);
    }

    /// `dispatch` with one text field.
    pub fn say(&mut self, action: &str, key: &str, value: &str) {
        let payload: Json = [(key, value)].into_iter().collect();
        self.dispatch(action, payload);
    }

    /// What the pairing screen reads.
    pub fn state(&self) -> Json {
        Bridge::of(&self.engine)
            .published(&self.engine, "pairing")
            .expect("pairing published")
    }

    pub fn text(&self, key: &str) -> String {
        self.state()
            .get(key)
            .and_then(Json::as_str)
            .unwrap_or_default()
            .to_owned()
    }

    pub fn flag(&self, key: &str) -> bool {
        self.state()
            .get(key)
            .and_then(Json::as_bool)
            .unwrap_or_default()
    }

    pub fn phase(&self) -> String {
        self.text("phase")
    }

    /// Delivers what has come back, until `done` holds.
    pub fn until(&mut self, mut done: impl FnMut(&Phone) -> bool) -> bool {
        let deadline = Instant::now() + PATIENCE;
        loop {
            Platform::of(&self.engine).deliver(&self.engine);
            self.streams.pump(&self.engine);
            if done(self) {
                return true;
            }
            if Instant::now() >= deadline {
                return false;
            }
            std::thread::yield_now();
        }
    }

    /// Everything that has been promised is delivered, but for `held`
    /// exchanges an MC still keeps waiting.
    pub fn settle(&mut self, held: usize) {
        let want = self.base + held;
        assert!(
            self.until(|phone| Platform::of(&phone.engine).pending() <= want),
            "the phone did not settle: {} pending, {} wanted",
            Platform::of(&self.engine).pending(),
            want
        );
    }

    /// Lets go of what the engine awaits, as the app closing does.
    pub fn finish(&mut self) {
        Platform::of(&self.engine).finish(&self.engine);
        self.streams.pump(&self.engine);
    }

    /// Whether the client is open for `id`; empty when it is closed.
    pub fn open_for(&self) -> String {
        self.connection.open_for()
    }

    /// What the saved environments say: for each, its id, origin, its
    /// credential, and whether a connection of its own serves it.
    pub fn saved(&self) -> Vec<(String, String, String, bool)> {
        shell_controller::with::<SavedEnvironments, _>(&self.engine, |saved, _| {
            let Some(catalog) = saved.catalog() else {
                return Vec::new();
            };
            catalog
                .environments()
                .iter()
                .map(|environment| {
                    (
                        environment.id.clone(),
                        environment.origin.clone(),
                        catalog.connect(&environment.id).credential,
                        saved.link(&environment.id).is_some(),
                    )
                })
                .collect()
        })
        .unwrap_or_default()
    }

    /// Saves `id` as Settings > Connections does.
    pub fn save(&self, id: &str, label: &str, origin: &str, session: &str) -> Result<(), String> {
        let saved = SavedEnvironment {
            id: id.into(),
            label: label.into(),
            origin: origin.into(),
            expires_at: String::new(),
        };
        shell_controller::with::<SavedEnvironments, _>(&self.engine, |c, engine| {
            c.save(engine, saved, session)
        })
        .expect("the controller")
    }

    /// The rows the saved link of `id` lists, with thread t-<id>.
    pub fn list_on_link(&self, id: &str) {
        let listed = serde_json::json!({
            "t": "shell",
            "mcs": [{"mc": format!("mc-{id}"), "environment": {"environmentId": id}, "online": true}],
            "rows": [[format!("mc-{id}"), format!("t-{id}"), "thread", {"id": format!("t-{id}"), "title": id}]],
        });
        let rows = store::get(&self.engine).expect("the store");
        rows.borrow_mut().apply_from(
            listed.as_object().expect("a frame"),
            &Client::Link(id.into()),
        );
    }

    /// Whether the store shows thread t-<id> of environment `id`.
    pub fn shows(&self, id: &str) -> bool {
        store::get(&self.engine)
            .expect("the store")
            .borrow()
            .thread_row_on(id, &format!("t-{id}"))
            .is_some()
    }

    /// A link from outside the app.
    pub fn offer(&mut self, link: &str) {
        pairing::offer_link(&self.engine, link);
        self.streams.pump(&self.engine);
    }

    pub fn secrets(&self) -> Vec<String> {
        let mut kept: Vec<String> = self.secrets.secrets.borrow().values().cloned().collect();
        kept.sort();
        kept
    }

    pub fn cache(&self) -> &Path {
        &self.cache
    }
}
