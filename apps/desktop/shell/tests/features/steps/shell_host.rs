//! The desktop app finding, starting and attaching to its MC
//! (features/desktop/shell-host.feature): the shell's own host
//! (`hal_c2_shell::desktop_host`, `mc_launcher`) run as main.rs runs
//! it, against a scratch machine of the scenario's own.
//!
//! The machine is hermetic: the host reads an environment and a user
//! home under a scratch directory (`$TMPDIR`), never the runner's, so
//! `~/.t3`, `~/.hal-c2` and the XDG directories are the scratch's. The
//! MC it starts is a shell script standing in for a release
//! (`bin/hal_c2 start`): it records how it was started (its bootstrap
//! line, arguments, directory and environment) and then serves,
//! refuses its files or exits, as the scenario asks. The scenario's
//! fake MC answers for it on loopback: the host is told to use the fake
//! MC's port (`HAL_C2_MC_PORT`), and the fake MC's descriptor answers
//! only once the script has written its access token, as the real MC's
//! does once it has booted.
//!
//! The host starts lazily: "the user starts the desktop app" (shared
//! with storage_layout.rs) only asks for a start, and the first step
//! that looks at what the host did starts it and waits for what it
//! tells the shell.

use std::collections::HashMap;
use std::io::Write;
use std::net::TcpListener;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use hal_c2_shell::desktop_host::{self, DesktopHost, Event, Options, Told};
use hal_c2_shell::mc_launcher::{self, Launch, Live, McDirs, Plan, Resolution};
use hal_c2_shell::storage::Platform;
use serde_json::{Value, json};

use super::connection_health::{answer, descriptor, read_request, respond};
use crate::harness::{Failure, Outcome, Q, Steps};
use crate::world::World;
use crate::{expect, fail};

/// Longer than any start here takes: the script answers at once.
const PATIENCE: Duration = Duration::from_secs(20);

/// The token the started MC writes for the desktop app.
const MC_TOKEN: &str = "desktop-mc-token";

/// What the MC the host starts does once it has recorded its start.
#[derive(Clone, Copy, Default, PartialEq, Eq)]
enum Behaviour {
    /// Writes its token, answers, and runs until it is stopped.
    #[default]
    Serve,
    /// Another MC took its files while it booted: that MC says where it
    /// listens, and this one exits with `HOME_IN_USE`.
    Refused,
    /// Exits with this code before it answers.
    Exit(i32),
    /// Runs without ever answering.
    Hold,
}

#[derive(Default)]
struct Host {
    scratch: Option<tempfile::TempDir>,
    /// The host's environment (`Live::env`), nothing of the runner's.
    env: HashMap<String, String>,
    /// main.rs's host arguments.
    args: Vec<String>,
    behaviour: Behaviour,
    /// No release beside the executable, as in a checkout.
    no_bundled: bool,
    /// Whether a port is free, when the scenario says (else every one is).
    is_free: Option<Arc<dyn Fn(u16) -> bool + Send + Sync>>,
    /// Starts asked for, and runs started.
    requested: usize,
    runs: usize,
    host: Option<DesktopHost>,
    told: Arc<Mutex<Vec<Told>>>,
    /// What the current run told the shell.
    heard: Option<Event>,
    /// The token the MC the shell should be given keeps.
    expected_token: String,
    /// The current run's descriptor gate: open once its MC wrote `up`.
    gate_open: Arc<AtomicBool>,
    /// What the first run's MC served as its environment.
    first_environment: String,
    /// A program on a port (the scenario's "another program").
    listener: Option<TcpListener>,
    /// A web app's server, stopped with the scenario.
    web: Option<Arc<AtomicBool>>,
    /// Processes the scenario started itself (an MC already running).
    held: Vec<Child>,
    /// A launch from the checkout, planned.
    checkout_plan: Option<Plan>,
    /// The fake MC's address, where every MC here answers.
    origin: String,
    /// An MC's files were planted: the fake MC answers from the start.
    planted: bool,
    /// The address a link names, for what the desktop app says of it.
    address: String,
}

impl Drop for Host {
    fn drop(&mut self) {
        if let Some(host) = self.host.take() {
            host.stop();
        }
        if let Some(stop) = &self.web {
            stop.store(true, Ordering::SeqCst);
        }
        // Only what this scenario spawned, by the handle it kept.
        for child in &mut self.held {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

fn host(world: &mut World) -> &mut Host {
    let host = world.part::<Host>();
    if host.scratch.is_none() {
        let scratch = tempfile::Builder::new()
            .prefix("shell-host")
            .tempdir()
            .expect("a scratch machine under $TMPDIR");
        std::fs::create_dir_all(scratch.path().join("user")).expect("the scratch user's home");
        host.scratch = Some(scratch);
    }
    host
}

impl Host {
    fn scratch(&self) -> &Path {
        self.scratch.as_ref().expect("the scratch machine").path()
    }

    /// The scratch user's home: what `~` is for the host.
    fn user_home(&self) -> PathBuf {
        self.scratch().join("user")
    }

    /// A path a scenario names, on the scratch machine: `~/x` in the
    /// scratch user's home, an absolute path under the scratch root.
    fn path(&self, named: &str) -> PathBuf {
        let named = named.trim().trim_matches('"');
        if let Some(rest) = named.strip_prefix("~/") {
            return self.user_home().join(rest);
        }
        self.scratch().join(named.trim_start_matches('/'))
    }

    fn bundled(&self) -> PathBuf {
        self.scratch().join("app/share/hal-c2/hal-c2-mc/bin/hal_c2")
    }

    fn release(&self) -> PathBuf {
        self.scratch().join("release")
    }

    fn checkout(&self) -> PathBuf {
        self.scratch().join("checkout/apps/server-ex")
    }

    fn node(&self) -> PathBuf {
        self.scratch().join("app/share/hal-c2/bin/node")
    }

    /// Where run `run`'s MC records how it was started.
    fn record(&self, run: usize) -> PathBuf {
        self.scratch().join(format!("record/{run}"))
    }

    fn current_record(&self) -> PathBuf {
        self.record(self.runs)
    }

    fn base_dir(&self) -> Option<PathBuf> {
        self.args
            .iter()
            .find_map(|a| a.strip_prefix("--base-dir="))
            .map(PathBuf::from)
    }

    fn env_fn(&self) -> impl Fn(&str) -> Option<String> + Send + Sync + 'static {
        let env = self.env.clone();
        move |name| env.get(name).cloned()
    }

    fn live(&self) -> Live {
        let mut live = Live::process(
            self.bundled(),
            if self.checkout().join("mix.exs").exists() {
                self.checkout()
            } else {
                self.scratch().join("no-checkout")
            },
            self.node(),
        );
        live.env = Arc::new(self.env_fn());
        live.user_home = self.user_home();
        live.platform = Platform::Unix;
        live.timeout = PATIENCE;
        live.is_free = self.is_free.clone().unwrap_or_else(|| Arc::new(|_| true));
        live
    }

    /// The launch the host resolves, and the files its MC opens: the
    /// bundled release counts as there before its script is written.
    fn launch_and_dirs(&self) -> Option<(Launch, McDirs)> {
        let env = self.env_fn();
        let live = self.live();
        let bundled = (!self.no_bundled).then(|| self.bundled());
        let exists = |p: &Path| p.exists() || bundled.as_deref() == Some(p);
        let launch =
            mc_launcher::resolve_launch(&env, &live.bundled, &live.source, &exists).ok()?;
        let dirs = mc_launcher::mc_dirs(
            &launch,
            self.base_dir().as_deref(),
            &env,
            &live.user_home,
            live.platform,
        )
        .ok()?;
        Some((launch, dirs))
    }

    /// Every MC script the host could start, written for the current
    /// run: the bundled release (unless there is none) and a configured
    /// one, if the scenario configured one.
    fn write_scripts(&self) -> Outcome {
        let dirs = self.launch_and_dirs().map(|(_, dirs)| dirs);
        if !self.no_bundled {
            write_script(&self.bundled(), "bundled", self, dirs.as_ref())?;
        }
        if self.env.contains_key("HAL_C2_MC_RELEASE") {
            write_script(
                &self.release().join("bin/hal_c2"),
                "release",
                self,
                dirs.as_ref(),
            )?;
        }
        Ok(())
    }

    /// The `ran-<name>` marks of every run so far: which MCs started.
    fn started(&self) -> Vec<String> {
        let mut ran = Vec::new();
        for run in 1..=self.runs.max(1) {
            if let Ok(entries) = std::fs::read_dir(self.record(run)) {
                for entry in entries.flatten() {
                    let name = entry.file_name().to_string_lossy().into_owned();
                    if let Some(name) = name.strip_prefix("ran-") {
                        ran.push(name.to_owned());
                    }
                }
            }
        }
        ran
    }

    fn recorded(&self, what: &str) -> Option<String> {
        std::fs::read_to_string(self.current_record().join(what)).ok()
    }

    /// The started MC's environment, as it recorded it.
    fn recorded_env(&self, name: &str) -> Option<String> {
        let env = self.recorded("env")?;
        env.lines()
            .find_map(|line| line.strip_prefix(&format!("{name}=")))
            .map(str::to_owned)
    }

    fn bootstrap(&self) -> Outcome<Value> {
        let line = self
            .recorded("bootstrap")
            .ok_or_else(|| Failure("the MC was given no bootstrap line".into()))?;
        serde_json::from_str(line.trim())
            .map_err(|e| Failure(format!("the bootstrap line {line:?} is not JSON: {e}")))
    }
}

/// Single-quoted for sh.
fn sh(path: impl AsRef<std::ffi::OsStr>) -> String {
    format!(
        "'{}'",
        path.as_ref().to_string_lossy().replace('\'', "'\\''")
    )
}

/// The stand-in MC at `path`: records its start under the run's record,
/// then behaves as the scenario asks, keeping its files in `dirs`.
fn write_script(path: &Path, name: &str, host: &Host, dirs: Option<&McDirs>) -> Outcome {
    let record = host.current_record();
    let (data, state) = dirs
        .map(|d| (d.data.clone(), d.state.clone()))
        .unwrap_or_else(|| {
            (
                host.scratch().join("nowhere"),
                host.scratch().join("nowhere"),
            )
        });
    let behaviour = match host.behaviour {
        Behaviour::Serve => format!(
            "mkdir -p \"$data\" \"$state\"\n\
             [ -s \"$data/environment-id\" ] || printf 'env-%s' $$ > \"$data/environment-id\"\n\
             printf '%s' {token} > \"$data/access-token.part\"\n\
             mv \"$data/access-token.part\" \"$data/access-token\"\n\
             cp \"$data/environment-id\" \"$record/up\"\n\
             exec sleep 600\n",
            token = sh(MC_TOKEN),
        ),
        Behaviour::Refused => format!(
            "mkdir -p \"$data\" \"$state\"\n\
             printf '%s' {token} > \"$data/access-token\"\n\
             printf '%s' {runtime} > \"$state/server-runtime.json\"\n\
             : > \"$record/up\"\n\
             exit {code}\n",
            token = sh(&host.expected_token),
            runtime = sh(json!({"origin": host.origin, "pid": std::process::id()}).to_string()),
            code = mc_launcher::HOME_IN_USE,
        ),
        Behaviour::Exit(code) => format!("exit {code}\n"),
        Behaviour::Hold => "exec sleep 600\n".to_owned(),
    };
    let script = format!(
        "#!/bin/sh\n\
         record={record}\n\
         data={data}\n\
         state={state}\n\
         mkdir -p \"$record\"\n\
         IFS= read -r boot\n\
         printf '%s\\n' \"$boot\" > \"$record/bootstrap\"\n\
         printf '%s\\n' \"$@\" > \"$record/args\"\n\
         pwd > \"$record/cwd\"\n\
         env > \"$record/env\"\n\
         echo $$ > \"$record/pid\"\n\
         : > \"$record/ran-{name}\"\n\
         {behaviour}",
        record = sh(&record),
        data = sh(&data),
        state = sh(&state),
    );
    write_executable(path, &script)
}

fn write_executable(path: &Path, script: &str) -> Outcome {
    let made = (|| -> std::io::Result<()> {
        std::fs::create_dir_all(path.parent().unwrap_or(Path::new("/")))?;
        std::fs::write(path, script)?;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755))
    })();
    made.map_err(|e| Failure(format!("cannot write {}: {e}", path.display())))
}

/// Plants the files of an MC that already runs on `dirs`: its runtime
/// record (its address and a live pid) and, if given, its token.
fn plant_running(dirs: &McDirs, origin: &str, pid: u32, token: Option<&str>) -> Outcome {
    let planted = (|| -> std::io::Result<()> {
        std::fs::create_dir_all(&dirs.state)?;
        std::fs::create_dir_all(&dirs.data)?;
        std::fs::write(
            dirs.state.join("server-runtime.json"),
            json!({"origin": origin, "pid": pid}).to_string(),
        )?;
        if let Some(token) = token {
            std::fs::write(dirs.data.join("access-token"), token)?;
        }
        Ok(())
    })();
    planted.map_err(|e| Failure(format!("cannot plant a running MC: {e}")))
}

/// What `the user starts the desktop app` asks of the host; the steps
/// that look at the host start it.
pub fn requested(world: &mut World) {
    host(world).requested += 1;
}

/// The host started for each start asked for, without waiting for
/// what it tells the shell.
fn begin(world: &mut World) -> Outcome {
    let port = world.mc.port();
    let origin = world.mc.origin();
    let state = host(world);
    if state.requested == 0 {
        state.requested = 1;
    }
    if state.runs >= state.requested {
        return Ok(());
    }
    if let Some(previous) = state.host.take() {
        previous.stop();
    }
    state.runs += 1;
    state.origin = origin;
    state.heard = None;
    state.told.lock().unwrap().clear();
    state.gate_open.store(state.planted, Ordering::SeqCst);
    let attach = state.args.iter().any(|a| a.starts_with("--attach="));
    if !attach && !state.env.contains_key("HAL_C2_MC_PORT") && state.is_free.is_none() {
        state.env.insert("HAL_C2_MC_PORT".into(), port.to_string());
    }
    state.write_scripts()?;
    let record = state.current_record();
    let gate = state.gate_open.clone();
    if !attach {
        // The fake MC answers for the started one once it is up, as an
        // MC's descriptor does once it has booted.
        world
            .mc
            .on_raw("/.well-known/hal-c2/environment", move |mc, stream, _| {
                let up = std::fs::read_to_string(record.join("up")).ok();
                if up.is_none() && !gate.load(Ordering::SeqCst) {
                    answer(stream, 503, "starting", "text/plain");
                    return Ok(());
                }
                if let Some(id) = up
                    .map(|id| id.trim().to_owned())
                    .filter(|id| !id.is_empty())
                {
                    mc.environment_id = id;
                }
                let descriptor = descriptor(mc);
                answer(stream, 200, &descriptor.to_string(), "application/json");
                Ok(())
            });
    }
    let state = host(world);
    let told = state.told.clone();
    let started = DesktopHost::new(
        Options {
            arguments: state.args.clone(),
            live: Some(state.live()),
        },
        move |event| told.lock().unwrap().push(event),
    );
    started.start();
    state.host = Some(started);
    Ok(())
}

/// The host started for each start asked for, and what the latest run
/// told the shell.
fn started(world: &mut World) -> Outcome<Event> {
    begin(world)?;
    if let Some(event) = host(world).heard.clone() {
        return Ok(event);
    }
    let told = host(world).told.clone();
    world.wait_within(
        PATIENCE,
        |_| !told.lock().unwrap().is_empty(),
        |_| "the desktop app to tell the shell where its MC is".into(),
    )?;
    let state = host(world);
    let first = told.lock().unwrap().first().cloned();
    let heard = first.and_then(|told| state.host.as_ref()?.heard(told));
    let Some(event) = heard else {
        fail!("what the desktop app told the shell was from a run it had left");
    };
    state.gate_open.store(true, Ordering::SeqCst);
    state.heard = Some(event.clone());
    Ok(event)
}

fn ready(world: &mut World) -> Outcome<(String, String)> {
    match started(world)? {
        Event::Ready { origin, token } => Ok((origin, token)),
        Event::Failed(why) => fail!("the desktop app failed to start: {why}"),
    }
}

fn failed(world: &mut World) -> Outcome<String> {
    match started(world)? {
        Event::Failed(why) => Ok(why),
        Event::Ready { origin, .. } => fail!("the desktop app started, on {origin}"),
    }
}

/// The shell is told `origin` and `token`, and opens on them.
fn opens_on(world: &mut World, token: &str) -> Outcome {
    let (origin, given) = ready(world)?;
    let wanted = world.mc.origin();
    expect!(origin == wanted, "the shell is told {origin}, not {wanted}");
    expect!(
        given == token,
        "the shell is given the token {given:?}, not {token:?}"
    );
    world.connect_with(&given)
}

/// No MC the host could start ran.
fn none_started(world: &mut World) -> Outcome {
    started(world)?;
    let ran = host(world).started();
    expect!(ran.is_empty(), "the desktop app started {ran:?}");
    Ok(())
}

/// A port nothing listens on: taken, then let go.
fn closed_port() -> Outcome<u16> {
    let probe = TcpListener::bind("127.0.0.1:0").map_err(|e| Failure(e.to_string()))?;
    let port = probe
        .local_addr()
        .map_err(|e| Failure(e.to_string()))?
        .port();
    drop(probe);
    Ok(port)
}

/// The fake MC pairs a link whose token is `link` (`/oauth/token`),
/// selling the session `session`, and refuses any other.
fn pairs(world: &mut World, link: &'static str, session: &'static str) {
    world.mc.on_raw("/oauth/token", move |_, mut stream, _| {
        let request = read_request(&mut stream);
        if request.contains(&format!("subject_token={link}&")) {
            respond(
                stream,
                200,
                &json!({"access_token": session}).to_string(),
                "application/json",
            );
        } else {
            respond(
                stream,
                400,
                &json!({"error": "invalid_grant"}).to_string(),
                "application/json",
            );
        }
        Ok(())
    });
}

fn attach_to(world: &mut World, link: &str) {
    let state = host(world);
    state.args = desktop_host::arguments(Some(link), false, None, &[]);
    state.requested += 1;
}

/// The development profile's files (`mise run mc`'s): the scratch
/// user's `hal-c2-dev` directories.
fn dev_dirs(state: &Host) -> McDirs {
    McDirs {
        data: state.user_home().join(".local/share/hal-c2-dev/elixir"),
        state: state.user_home().join(".local/state/hal-c2-dev/elixir"),
    }
}

/// An MC `mise run mc` runs: a process of its own (a stand-in that runs
/// until the scenario ends), its runtime record and token in the
/// development profile's files, answering at the fake MC's address.
fn mise_run_mc(world: &mut World) -> Outcome {
    let origin = world.mc.origin();
    let state = host(world);
    let held = match Command::new("sleep").arg("600").spawn() {
        Ok(held) => held,
        Err(e) => fail!("cannot start a process: {e}"),
    };
    let pid = held.id();
    state.held.push(held);
    state.expected_token = "dev-mc-token".into();
    let dirs = dev_dirs(state);
    plant_running(&dirs, &origin, pid, Some("dev-mc-token"))
}

/// The checkout's MC, as the host would start it: planned, then started
/// with a stand-in for `mix` (the real one would build and boot the
/// checkout), which records how it ran.
fn run_from_checkout(world: &mut World) -> Outcome {
    let state = host(world);
    state.no_bundled = true;
    let checkout = state.checkout();
    write_executable(&checkout.join("mix.exs"), "# the checkout's MC\n")?;
    let live = state.live();
    let args = mc_launcher::parse_host_args(&state.args).map_err(Failure)?;
    let env = state.env_fn();
    let plan = mc_launcher::plan(
        &args,
        &env,
        &live.user_home,
        live.platform,
        &Resolution {
            bundled: &live.bundled,
            source: &live.source,
            exists: &|p: &Path| p.exists(),
            is_alive: live.is_alive.as_ref(),
            is_free: &|_| true,
        },
    )
    .map_err(Failure)?;
    let Plan::Start { launch, port, dirs } = &plan else {
        fail!("the desktop app found an MC instead of starting one: {plan:?}");
    };
    state.runs += 1;
    let mix = state.scratch().join("bin/mix");
    write_script(&mix, "mix", state, Some(dirs))?;
    let stand_in = Launch {
        command: mix,
        ..launch.clone()
    };
    let mut mc = mc_launcher::start_mc(&stand_in, *port, args.base_dir.as_deref(), &live.node)
        .map_err(Failure)?;
    let record = state.current_record();
    state.checkout_plan = Some(plan);
    let up = world.wait_within(
        PATIENCE,
        |_| record.join("up").exists(),
        |_| "the checkout's MC to start".into(),
    );
    mc.stop(Duration::from_secs(2));
    up
}

fn checkout_launch(world: &mut World) -> Outcome<(Launch, McDirs)> {
    match host(world).checkout_plan.clone() {
        Some(Plan::Start { launch, dirs, .. }) => Ok((launch, dirs)),
        other => fail!("the desktop app planned {other:?} from the checkout"),
    }
}

/// Serves a web app (not an MC) on loopback until the scenario ends.
fn web_app(state: &mut Host) -> Outcome<String> {
    let listener = TcpListener::bind("127.0.0.1:0").map_err(|e| Failure(e.to_string()))?;
    let port = listener
        .local_addr()
        .map_err(|e| Failure(e.to_string()))?
        .port();
    listener
        .set_nonblocking(true)
        .map_err(|e| Failure(e.to_string()))?;
    let stop = Arc::new(AtomicBool::new(false));
    state.web = Some(stop.clone());
    std::thread::spawn(move || {
        while !stop.load(Ordering::SeqCst) {
            match listener.accept() {
                Ok((mut stream, _)) => {
                    let _ = stream.set_nonblocking(false);
                    let _ = read_request(&mut stream);
                    let page = "<!doctype html><title>A web app</title>";
                    let _ = write!(
                        stream,
                        "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{page}",
                        page.len()
                    );
                }
                Err(_) => std::thread::sleep(Duration::from_millis(20)),
            }
        }
    });
    Ok(format!("http://127.0.0.1:{port}"))
}

pub fn register(steps: &mut Steps) {
    // How the desktop app is started.
    steps.step("the desktop app's HAL-C2 home is (.+)", |world, c, _| {
        let state = host(world);
        let home = state.path(&c[0]);
        state.args.push(format!("--base-dir={}", home.display()));
        Ok(())
    });
    steps.step(&format!("{Q} names an MC release"), |world, c, _| {
        let state = host(world);
        let release = state.release();
        state
            .env
            .insert(c[0].clone(), release.display().to_string());
        Ok(())
    });
    steps.step(
        "a developer starts the desktop app with --dev and no home directory",
        |world, _, _| {
            let state = host(world);
            state.args.push("--dev".into());
            state.requested += 1;
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} is (a relative path|a directory in ~/\\.t3)"),
        |world, c, _| {
            let state = host(world);
            let home = if c[1] == "a relative path" {
                "mc-home".to_owned()
            } else {
                state.user_home().join(".t3/mc").display().to_string()
            };
            state.env.insert(c[0].clone(), home);
            Ok(())
        },
    );
    steps.step("no MC release is configured or bundled", |world, _, _| {
        let state = host(world);
        state.no_bundled = true;
        state.env.remove("HAL_C2_MC_RELEASE");
        Ok(())
    });
    steps.step(
        &format!("{Q} is {Q} where the desktop app starts"),
        |world, c, _| {
            // The host's own environment. What it starts inherits the
            // runner's process environment, which a step cannot change
            // while other threads run; the MC's MIX_ENV is the host's to
            // set either way.
            host(world).env.insert(c[0].clone(), c[1].clone());
            Ok(())
        },
    );
    steps.step(
        "no HAL-C2 home is set for the desktop app",
        |world, _, _| {
            let state = host(world);
            state.env.remove("HAL_C2_HOME");
            state.env.remove("HAL_C2_MC_HOME");
            state.args.retain(|a| !a.starts_with("--base-dir="));
            Ok(())
        },
    );
    steps.step(
        "another program listens on the MC's default port",
        |world, _, _| {
            // The MC's default port is this machine's own MC's (3780), so
            // the scenario says it is taken rather than taking it.
            host(world).is_free = Some(Arc::new(|port| port != 3780));
            host(world).behaviour = Behaviour::Hold;
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} names a port another program listens on"),
        |world, c, _| {
            let listener = match TcpListener::bind("127.0.0.1:0") {
                Ok(listener) => listener,
                Err(e) => fail!("{e}"),
            };
            let port = listener.local_addr().map(|a| a.port()).unwrap_or(0);
            let state = host(world);
            state.listener = Some(listener);
            state.env.insert(c[0].clone(), port.to_string());
            state.is_free = Some(Arc::new(mc_launcher::port_is_free));
            Ok(())
        },
    );
    steps.step("the MC exits before it answers", |world, _, _| {
        host(world).behaviour = Behaviour::Exit(3);
        Ok(())
    });

    // An MC already on the desktop's files.
    steps.step(
        "the background service runs an MC on the files the desktop app's MC would use",
        |world, _, _| {
            let origin = world.mc.origin();
            let state = host(world);
            let Some((_, dirs)) = state.launch_and_dirs() else {
                fail!("the desktop app's MC has no files");
            };
            state.expected_token = "service-token".into();
            state.planted = true;
            plant_running(&dirs, &origin, std::process::id(), Some("service-token"))
        },
    );
    steps.step("that MC's access token cannot be read", |world, _, _| {
        let state = host(world);
        let Some((_, dirs)) = state.launch_and_dirs() else {
            fail!("the desktop app's MC has no files");
        };
        let _ = std::fs::remove_file(dirs.data.join("access-token"));
        Ok(())
    });
    steps.step(
        "the background service starts an MC on the files the desktop app's MC would use",
        |world, _, _| {
            let state = host(world);
            state.expected_token = "service-token".into();
            state.behaviour = Behaviour::Refused;
            Ok(())
        },
    );
    steps.step(
        "the user starts the desktop app before that MC says where it listens",
        |world, _, _| {
            requested(world);
            Ok(())
        },
    );

    // Restarting.
    steps.step("the user started the desktop app before", |world, _, _| {
        requested(world);
        let (_, token) = ready(world)?;
        world.connect_with(&token)?;
        let environment = world.mc.environment_id.clone();
        let state = host(world);
        state.first_environment = environment;
        if let Some(previous) = state.host.take() {
            previous.stop();
        }
        world.quit()
    });
    steps.step("the user starts the desktop app again", |world, _, _| {
        requested(world);
        world.launch();
        Ok(())
    });
    steps.step(
        "the shell connects to an MC with the same environment as before",
        |world, _, _| {
            let (origin, token) = ready(world)?;
            let wanted = world.mc.origin();
            expect!(origin == wanted, "the shell is told {origin}, not {wanted}");
            world.connect_with(&token)?;
            let before = host(world).first_environment.clone();
            let now = world.mc.environment_id.clone();
            expect!(
                !before.is_empty() && now == before,
                "the MC is the environment {now:?}, it was {before:?}"
            );
            Ok(())
        },
    );

    // Attaching.
    steps.step("an MC is running on this machine", |world, _, _| {
        pairs(world, "link-1", "session-1");
        host(world).expected_token = "session-1".into();
        Ok(())
    });
    steps.step(
        "an MC is running whose runtime record this machine does not have",
        |world, _, _| {
            pairs(world, "link-1", "session-1");
            let state = host(world);
            state.expected_token = "session-1".into();
            let dirs = dev_dirs(state);
            expect!(
                !dirs.state.join("server-runtime.json").exists(),
                "this machine has a runtime record"
            );
            Ok(())
        },
    );
    steps.step("`mise run mc` runs an MC on this machine", |world, _, _| {
        mise_run_mc(world)
    });
    steps.step(
        "the user starts the desktop app with that MC's pairing link",
        |world, _, _| {
            let link = format!("{}/pair#token=link-1", world.mc.origin());
            attach_to(world, &link);
            Ok(())
        },
    );
    steps.step(
        "the user starts the desktop app with a pairing link that MC has spent or never issued",
        |world, _, _| {
            let link = format!("{}/pair#token=spent-1", world.mc.origin());
            attach_to(world, &link);
            Ok(())
        },
    );
    steps.step(
        "the user starts the desktop app with the address of a web app",
        |world, _, _| {
            let address = web_app(host(world))?;
            attach_to(world, &address);
            Ok(())
        },
    );
    steps.step(
        "the user starts the desktop app with a pairing link for an MC that is not running",
        |world, _, _| {
            let port = closed_port()?;
            host(world).address = format!("http://127.0.0.1:{port}");
            attach_to(world, &format!("http://127.0.0.1:{port}/pair#token=link-1"));
            Ok(())
        },
    );
    steps.step(
        "the desktop app is attached to a running MC",
        |world, _, _| {
            mise_run_mc(world)?;
            let link = format!("{}/pair#token=link-1", world.mc.origin());
            attach_to(world, &link);
            let (_, token) = ready(world)?;
            expect!(token == "dev-mc-token", "the shell is given {token:?}");
            Ok(())
        },
    );

    // Quitting.
    steps.step("the desktop app started its MC", |world, _, _| {
        requested(world);
        ready(world)?;
        Ok(())
    });
    steps.step("the user quits the desktop app", |world, _, _| {
        if let Some(started) = host(world).host.take() {
            started.stop();
        }
        world.quit()
    });
    steps.step("the MC stops", |world, _, _| {
        let state = host(world);
        let Some(pid) = state
            .recorded("pid")
            .and_then(|pid| pid.trim().parse::<i64>().ok())
        else {
            fail!("the desktop app started no MC");
        };
        expect!(
            !mc_launcher::process_is_alive(pid),
            "the MC (pid {pid}) still runs"
        );
        Ok(())
    });
    steps.step("the MC keeps running", |world, _, _| {
        let state = host(world);
        let Some(held) = state.held.first_mut() else {
            fail!("no MC runs on this machine");
        };
        let pid = held.id();
        expect!(
            matches!(held.try_wait(), Ok(None)),
            "the MC (pid {pid}) was stopped"
        );
        let origin = world.mc.origin();
        let answered = Arc::new(Mutex::new(None));
        let probe = answered.clone();
        std::thread::spawn(move || {
            let found = mc_launcher::fetch_descriptor(&origin, Duration::from_secs(2));
            *probe.lock().unwrap() = Some(found);
        });
        world.wait_within(
            PATIENCE,
            |_| answered.lock().unwrap().is_some(),
            |_| "the MC to answer".into(),
        )?;
        let found = answered.lock().unwrap().take();
        expect!(
            matches!(found, Some(Ok(Some(())))),
            "the MC does not answer: {found:?}"
        );
        Ok(())
    });

    // What the host did.
    steps.step(
        &format!("an MC starts with the HAL-C2 home {Q}"),
        |world, c, _| {
            ready(world)?;
            let state = host(world);
            let wanted = state.path(&c[0]);
            let bootstrap = state.bootstrap()?;
            let home = bootstrap["halC2Home"]
                .as_str()
                .unwrap_or_default()
                .to_owned();
            expect!(
                Path::new(&home) == wanted,
                "the MC's bootstrap is {bootstrap}, its home not {}",
                wanted.display()
            );
            Ok(())
        },
    );
    steps.step(
        "its bootstrap reaches it on standard input, not on the command line",
        |world, _, _| {
            ready(world)?;
            let state = host(world);
            let bootstrap = state.bootstrap()?;
            let home = bootstrap["halC2Home"]
                .as_str()
                .unwrap_or_default()
                .to_owned();
            let args = state.recorded("args").unwrap_or_default();
            expect!(
                !home.is_empty() && !args.contains(&home),
                "the MC's command line is {args:?}"
            );
            let told = state.recorded_env("HAL_C2_BOOTSTRAP_STDIN");
            expect!(
                told.as_deref() == Some("1"),
                "the MC is not told to read its bootstrap from standard input ({told:?})"
            );
            Ok(())
        },
    );
    steps.step(
        "the shell is told the desktop MC's address and the MC's own access token",
        |world, _, _| {
            ready(world)?;
            let state = host(world);
            let Some((_, dirs)) = state.launch_and_dirs() else {
                fail!("the desktop app's MC has no files");
            };
            let Some(written) = mc_launcher::read_access_token(&dirs.data) else {
                fail!("the MC wrote no token in {}", dirs.data.display());
            };
            expect!(written == MC_TOKEN, "the MC wrote {written:?}");
            opens_on(world, &written)
        },
    );
    steps.step(
        "the shell is told (?:that|the service) MC's address and (?:the MC's|its) own access token",
        |world, _, _| {
            let token = host(world).expected_token.clone();
            opens_on(world, &token)
        },
    );
    steps.step(
        "the shell is told that MC's address and the session its pairing link opened",
        |world, _, _| {
            let token = host(world).expected_token.clone();
            opens_on(world, &token)
        },
    );
    steps.step("that release is started", |world, _, _| {
        ready(world)?;
        let ran = host(world).started();
        expect!(ran == ["release"], "the desktop app started {ran:?}");
        Ok(())
    });
    steps.step(
        "(?:no MC is started|the desktop app starts no MC of its own)",
        |world, _, _| none_started(world),
    );
    steps.step(
        "the desktop app's own MC stops, refused the files",
        |world, _, _| {
            ready(world)?;
            let state = host(world);
            let ran = state.started();
            expect!(ran == ["bundled"], "the desktop app started {ran:?}");
            let pid = state
                .recorded("pid")
                .and_then(|pid| pid.trim().parse::<i64>().ok())
                .unwrap_or_default();
            expect!(
                pid > 0 && !mc_launcher::process_is_alive(pid),
                "the desktop app's MC (pid {pid}) still runs"
            );
            Ok(())
        },
    );
    steps.step("the MC listens on the next free port", |world, _, _| {
        begin(world)?;
        let record = host(world).current_record();
        world.wait_within(
            PATIENCE,
            |_| record.join("bootstrap").exists(),
            |_| "the MC to start".into(),
        )?;
        let state = host(world);
        let bootstrap = state.bootstrap()?;
        if let Some(started) = state.host.take() {
            started.stop();
        }
        expect!(
            bootstrap["port"] == json!(3781),
            "the MC is told to listen with {bootstrap}"
        );
        Ok(())
    });

    // Checkout.
    steps.step(
        "(?:the user starts the desktop app|the desktop app starts its MC) from a checkout",
        |world, _, _| run_from_checkout(world),
    );
    steps.step("the MC runs from the checkout's source", |world, _, _| {
        let (launch, _) = checkout_launch(world)?;
        let state = host(world);
        let checkout = state.checkout();
        expect!(
            launch.command == Path::new("mix")
                && launch.args == ["hal_c2.server"]
                && launch.cwd.as_deref() == Some(checkout.as_path()),
            "the desktop app runs {launch:?}"
        );
        let cwd = state.recorded("cwd").unwrap_or_default();
        let ran_in = std::fs::canonicalize(cwd.trim()).ok();
        expect!(
            ran_in.is_some() && ran_in == std::fs::canonicalize(&checkout).ok(),
            "the MC ran in {cwd:?}, not {}",
            checkout.display()
        );
        Ok(())
    });
    steps.step(
        &format!("that MC runs with {Q} set to {Q}"),
        |world, c, _| {
            let set = host(world).recorded_env(&c[0]);
            expect!(
                set.as_deref() == Some(c[1].as_str()),
                "the MC ran with {} {set:?}",
                c[0]
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the shell looks for the MC's access token in the {Q} data directory"),
        |world, c, _| {
            let (_, dirs) = checkout_launch(world)?;
            let wanted = host(world)
                .user_home()
                .join(".local/share")
                .join(&c[0])
                .join("elixir");
            expect!(
                dirs.data == wanted,
                "the shell looks in {}",
                dirs.data.display()
            );
            Ok(())
        },
    );
    steps.step(
        "the MC is told to run its JavaScript sidecars with the Node that runs the desktop host",
        |world, _, _| {
            ready(world)?;
            let state = host(world);
            let node = state.recorded_env("HAL_C2_NODE_COMMAND");
            let wanted = state.node().display().to_string();
            expect!(
                node.as_deref() == Some(wanted.as_str()),
                "the MC runs its sidecars on {node:?}"
            );
            Ok(())
        },
    );

    // What the desktop app says.
    steps.step(
        "the desktop app says the release needs a home directory",
        |world, _, _| {
            let why = failed(world)?;
            expect!(
                why.contains("--dev") && why.contains("--home-dir"),
                "the desktop app says {why:?}"
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the desktop app says what {Q} must be"),
        |world, c, _| {
            let why = failed(world)?;
            expect!(
                why.starts_with(&format!("{} (", c[0])) && why.contains("must be an absolute path"),
                "the desktop app says {why:?}"
            );
            Ok(())
        },
    );
    steps.step(
        "the desktop app says the HAL-C2 home cannot be an old home",
        |world, _, _| {
            let why = failed(world)?;
            expect!(
                why.contains("must be a directory other than ~/.hal-c2 and ~/.t3"),
                "the desktop app says {why:?}"
            );
            Ok(())
        },
    );
    steps.step(
        "the start fails saying an MC already runs on those files",
        |world, _, _| {
            let why = failed(world)?;
            expect!(
                why.contains("already running on") && why.contains("access token cannot be read"),
                "the desktop app says {why:?}"
            );
            Ok(())
        },
    );
    steps.step(
        "the desktop app says the pairing link is invalid or expired",
        |world, _, _| {
            let why = failed(world)?;
            expect!(
                why.contains("is invalid or expired"),
                "the desktop app says {why:?}"
            );
            Ok(())
        },
    );
    steps.step(
        "the desktop app says that address is not a HAL-C2 MC",
        |world, _, _| {
            let why = failed(world)?;
            expect!(
                why.contains("is not a HAL-C2 MC"),
                "the desktop app says {why:?}"
            );
            Ok(())
        },
    );
    steps.step(
        "the desktop app says it cannot reach the MC at that address",
        |world, _, _| {
            let address = host(world).address.clone();
            let why = failed(world)?;
            expect!(
                why.starts_with(&format!("Cannot reach the MC at {address}")),
                "the desktop app says {why:?}"
            );
            Ok(())
        },
    );
    steps.step(
        "the desktop app says the MC failed to start, with its exit code",
        |world, _, _| {
            let why = failed(world)?;
            expect!(
                why.starts_with("The MC failed to start (exit code 3)"),
                "the desktop app says {why:?}"
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the desktop app says that port is in use and names {Q}"),
        |world, c, _| {
            let why = failed(world)?;
            expect!(
                why.contains("in use") && why.contains(&c[0]),
                "the desktop app says {why:?}"
            );
            Ok(())
        },
    );
}
