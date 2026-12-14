//! The phone's start-up, one for both ways it runs: the desktop binary's
//! window (`src/main.rs`) and the Android activity (`src/android.rs`).
//! Each says where the phone's home is and what it was opened with; the
//! rest (the side streams, the MC connection, the controllers and the
//! root) is the same.

use std::path::PathBuf;
use std::rc::Rc;

use hal_c2_shell::Launch;
use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::mc::Connection;
use hal_c2_shell::storage::{Profile, StoragePaths};
use ljos::prelude::{Engine, LogLevel, ObjectId};

/// What the phone starts with.
#[derive(Default)]
pub struct Start {
    pub launch: Launch,
    /// `--url`: pair with the MC this pairing link names, as entering it
    /// in the app does.
    pub url: Option<String>,
    /// A `hal-c2:` link the app was opened with: shown, never spent.
    pub offered: Option<String>,
}

/// Keeps the phone's files under one root, as mobile-qt resolves it
/// (<home>/config, data, state, cache); the config directory, which
/// holds the user's QML. Refused, without touching anything, when a
/// database there was left without its journal.
pub fn set_home(launch: &mut Launch, home: PathBuf) -> Result<PathBuf, Vec<String>> {
    let paths = StoragePaths::resolve(Some(&home), Profile::Installed);
    let stranded = hal_c2_shell::storage::carry_over(&paths);
    if !stranded.is_empty() {
        return Err(stranded);
    }
    let config_dir = paths.shell.clone();
    let _ = std::fs::create_dir_all(&config_dir);
    launch.config_dir = Some(config_dir.clone());
    launch.cache_dir = Some(paths.cache);
    launch.data_dir = Some(paths.data);
    launch.state_dir = Some(paths.state);
    Ok(config_dir)
}

/// Whether browser tabs draw here: through CEF where it runs, as the
/// desktop's do. Without it (a phone has none) they open in the system
/// browser, and this says why.
pub fn browser_tabs() -> Option<String> {
    match ljos_webengine::unavailable() {
        None => {
            hal_c2_shell::browser::set_supported(true);
            None
        }
        Some(why) => Some(why.to_string()),
    }
}

/// Starts the shell over a connection the pairing opens: no MC until the
/// phone pairs with one (or remembers one), so the controllers show the
/// pairing screen's world at once, as the Qt client's do.
pub fn start_shell(engine: &Engine, start: &Start, mc: Rc<dyn hal_c2_shell::mc::Mc>) {
    crate::install(
        engine,
        start.launch.data_dir.clone(),
        start.launch.config_dir.clone(),
    );
    // The licenses travel in the binary: an APK has no directory beside it.
    hal_c2_shell::controllers::licenses::set_manifest_text(engine, crate::LICENSES);
    hal_c2_shell::start_with(engine, &start.launch, mc, crate::registrations());
    // The MC's folders are never this device's (MobileApp).
    Bridge::of(engine).set_local_folder_import_enabled(engine, false);
    // An in-app pairing and a refused session name this device.
    hal_c2_shell::controller::with::<
        hal_c2_shell::controllers::connection_health::ConnectionHealth,
        _,
    >(engine, |health, _| {
        health.set_pairing_client(crate::device())
    });
    crate::start(engine);
    if let Some(link) = &start.url {
        Bridge::of(engine).dispatch(engine, "pairing.pair", serde_json::json!({"link": link}));
    }
    if let Some(link) = &start.offered {
        // A thread link opens its thread; any other is Pairing's to show.
        crate::notifications::open_link(engine, link);
    }
}

/// What the QML says that is wrong, through `say` (stderr on a desktop,
/// the log on a phone), each message once.
pub fn report_warnings(engine: &Engine, say: impl Fn(&str) + 'static) {
    let seen = std::cell::RefCell::new(std::collections::HashSet::new());
    engine.set_log_handler(move |entry| {
        if entry.level == LogLevel::Info && entry.category == "hal_c2.shell" {
            say(&format!("shell: {}", entry.message));
        } else if matches!(entry.level, LogLevel::Warning | LogLevel::Critical) {
            let first = entry.message.lines().next().unwrap_or("").trim().to_owned();
            if seen.borrow_mut().insert(first.clone()) {
                say(&format!("qml: {first}"));
            }
        }
    });
}

/// The window's setup: the side streams on the shell's frames, the MC
/// connection, the controllers, then Main.ljos's ShellLoader (the user's
/// shell or the built-in one), whose root it returns. `shown` runs once
/// the shell is active (the desktop binary's scripted steps).
pub fn set_up<M: Send + 'static>(
    setup: &mut ljos::Setup<'_, M>,
    start: &Start,
    shown: impl FnOnce(&Engine) + 'static,
) -> Result<ObjectId, ljos::SetupError> {
    let engine = setup.engine().clone();
    let wired = hal_c2_shell::streams::wire(&engine, setup);
    hal_c2_shell::clock::set_wake(&engine, wired.clock.waker());
    let connection = Connection::spawn(&wired.mc);
    start_shell(&engine, start, connection);
    hal_c2_shell::controllers::threads::set_wake(&engine, wired.local_cache.waker());
    hal_c2_shell::when_active(&engine, shown);
    hal_c2_shell::theme::set_application_font(&engine);
    // Each save of the user's files that was applied, or failed:
    // Runtime's lastError and the window's shell follow it.
    let weak = engine.downgrade();
    setup.on_user_report(move |_| {
        if let Some(engine) = weak.upgrade() {
            hal_c2_shell::runtime::reloaded(&engine);
        }
    });
    hal_c2_shell::runtime::set_hot_reload_enabled(&engine, cfg!(not(feature = "dev-qml")));
    hal_c2_shell::runtime::open(&engine).map_err(Into::into)
}
