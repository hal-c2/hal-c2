//! The HAL-C2 phone shell on Ljós: `HalC2.Mobile` (`MobileShell.qml`,
//! in packages/qml) over desktop's `HalC2.Shell`, the desktop's
//! shell with another root (docs/internals/mobile.md).
//!
//! Everything the desktop already has in Rust is reused as it is: the MC
//! client (`hal_c2_mc`), the controllers behind `Shell.state`, the Theme
//! and Runtime singletons and the Terminal item, started by
//! [`hal_c2_shell::start_with`]. This crate adds only what is the
//! phone's alone: its controllers ([`pairing`], [`scanner`],
//! [`notifications`], [`maintenance`], [`mobile_terminal`], [`layout`],
//! [`resume`]) and its QML entry (`qml/Main.ljos`); the C++ types the
//! phone's screens name (`TerminalEvents`, `TurnAgents`, #1624) are
//! the shell's native types now, so `qml/HalC2/Shell` has no stubs.

#[cfg(target_os = "android")]
mod android;
pub mod layout;
pub mod maintenance;
pub mod mobile_terminal;
pub mod notifications;
pub mod pairing;
pub mod pending_thread;
pub mod push_crypto;
pub mod push_inbox;
pub mod push_receiver;
pub mod push_system;
pub mod qr_reader;
pub mod resume;
pub mod scan_camera;
pub mod scanner;
pub mod start;
pub mod thread_status;

use std::path::{Path, PathBuf};

use hal_c2_shell::controller::{Registration, Scope};
use hal_c2_shell::qml::Roots;
use ljos::prelude::Engine;

/// The QML roots in this checkout: packages/qml (the bricks and the
/// phone's own screens, `HalC2.Mobile`) and this app's entry.
pub fn roots() -> Roots {
    let apps = Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .expect("mobile is in apps/");
    roots_with(apps, std::env::var_os("HAL_C2_BRICKS_DIR"))
}

/// [`roots`] with the desktop's `Roots::checkout` bricks override given
/// (`HAL_C2_BRICKS_DIR`), empty meaning none.
pub fn roots_with(apps: &Path, bricks: Option<std::ffi::OsString>) -> Roots {
    let mut roots = roots_at(apps);
    if let Some(bricks) = bricks.filter(|d| !d.is_empty()) {
        roots.bricks = bricks.into();
    }
    roots
}

/// [`roots`] under an `apps/` directory, for tests.
pub fn roots_at(apps: &Path) -> Roots {
    Roots {
        bricks: apps.join("../packages/qml"),
        shell: apps.join("mobile/qml"),
        extra: Vec::new(),
        user: None,
    }
}

/// The phone's QML as build.rs compiled it, with its sources: what the
/// app runs (`App::source`), and what the user's files in the config
/// dir are compiled against (`App::user_qml`), as the desktop shell's
/// pack (`hal_c2_shell::pack`) for its QML.
pub fn pack() -> ljos::MapSource {
    ljos::include_qml!("qml.pack")
}

/// The third-party license manifest the Open source licenses page reads
/// (build.rs embeds apps/mobile/licenses/third-party-licenses.json,
/// which `mise run mobile:licenses` writes; empty without it).
pub const LICENSES: &str = include_str!(concat!(env!("OUT_DIR"), "/third-party-licenses.json"));

/// The key of every QML file build.rs found, compiled or not.
pub const QML_FILES: &[&str] = include!(concat!(env!("OUT_DIR"), "/qml_files.rs"));

/// The QML files `pack` does not run, each with why: a release's
/// `--check`, as `hal_c2_shell::unpacked` for the desktop's pack.
pub fn unpacked(pack: &ljos::MapSource) -> Vec<(String, String)> {
    let mut failed: Vec<(String, String)> = pack
        .failures()
        .map(|(key, why)| (key.to_owned(), why.to_owned()))
        .collect();
    let packed: std::collections::HashSet<&str> = pack.keys().collect();
    for key in QML_FILES {
        if !packed.contains(key) && !failed.iter().any(|(k, _)| k == key) {
            failed.push((
                (*key).to_owned(),
                "not in the pack: it did not compile when the app was built".to_owned(),
            ));
        }
    }
    failed.sort();
    failed
}

/// Registers `HalC2.Shell` as the desktop shell does.
///
/// Also gives the engine the phone's bindings and handlers as build.rs
/// compiled them, beside the desktop's the shell's register gave it: a
/// file runs that code while it is as built, and dynamically once a
/// user's file replaces it.
pub fn register(engine: &Engine) {
    hal_c2_shell::register(engine);
    if let Err(e) = engine.register_compiled(ljos::include_compiled!("qml.rs")) {
        engine.warn(e.to_string());
    }
}

/// The phone's controllers beside the shell's, for
/// [`hal_c2_shell::start_with`]: name order is build, activation and
/// action order, as the shell's own.
pub fn registrations() -> Vec<Registration> {
    vec![
        Registration::new::<layout::MobileLayout>("mobileLayout", &[], Scope::Window),
        Registration::new::<maintenance::Maintenance>(
            "maintenance",
            &["maintenance"],
            Scope::Shared,
        ),
        Registration::new::<mobile_terminal::MobileTerminal>(
            "mobileTerminal",
            &["mobileTerminal"],
            Scope::Window,
        ),
        Registration::new::<notifications::Notifications>(
            "notifications",
            &["notifications"],
            Scope::Shared,
        ),
        Registration::new::<pairing::Pairing>("pairing", &["pairing"], Scope::Shared),
        Registration::new::<pending_thread::PendingThread>("pendingThread", &[], Scope::Window),
        Registration::new::<resume::ResumeConnection>("resume", &[], Scope::Shared),
        Registration::new::<scanner::Scanner>("scanner", &["scanner"], Scope::Shared),
        Registration::new::<thread_status::ThreadStatusLine>("threadStatus", &[], Scope::Window),
    ]
}

/// What an MC lists this device as (Pairing::thisDevice off Android): the
/// machine's name, a phone, and its OS. On a host build the window's size
/// says phone or tablet, not the device, so it says mobile; the Android
/// build (H2) asks the system, as mobile-qt does over JNI.
pub fn device() -> hal_c2_mc::pairing::Client {
    let model = hal_c2_shell::this_machine::host_name().unwrap_or_default();
    hal_c2_mc::pairing::Client {
        label: if model.trim().is_empty() {
            "HAL-C2 mobile".into()
        } else {
            format!("HAL-C2 on {}", model.trim())
        },
        device_type: "mobile".into(),
        os: match std::env::consts::OS {
            "linux" => "Linux",
            "macos" => "macOS",
            "windows" => "Windows",
            "android" => "Android",
            other => other,
        }
        .into(),
    }
}

/// The app is set up over `data` (the home's data directory, pairing.json
/// and the terminal's text size) and `config` (terminal.json's home, as
/// MobileApp keeps it in the shell's config). Before
/// [`hal_c2_shell::start_with`].
pub fn install(engine: &Engine, data: Option<PathBuf>, config: Option<PathBuf>) {
    hal_c2_shell::controllers::threads::set_phone(engine, true);
    notifications::set_data_dir(engine, data.clone());
    pairing::set_path(engine, data.map(|dir| dir.join("pairing.json")));
    mobile_terminal::set_store_path(engine, config.map(|dir| dir.join("terminal.json")));
    pairing::set_device(engine, device());
}

/// How long the phone waits for its connection's check to answer.
pub const PROBE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(3);

/// Opens the environment the phone remembers, if it has one
/// (MobileApp::start). After [`hal_c2_shell::start_with`], before the root.
pub fn start(engine: &Engine) {
    // A phone back in the foreground learns soon whether its connection
    // survived (MobileApp's setProbeTimeout).
    if let Some(mc) = hal_c2_shell::controller::mc(engine) {
        mc.set_probe_timeout(PROBE_TIMEOUT);
    }
    pairing::start(engine);
    notifications::start(engine);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_roots_name_the_bricks_and_the_entry() {
        let roots = roots_at(Path::new("/apps"));
        assert_eq!(roots.bricks, PathBuf::from("/apps/../packages/qml"));
        assert_eq!(roots.shell, PathBuf::from("/apps/mobile/qml"));
        assert!(roots.extra.is_empty());
    }

    #[test]
    fn the_bricks_override_replaces_only_the_bricks() {
        let apps = Path::new("/apps");
        let plain = roots_with(apps, None);
        assert_eq!(plain.bricks, PathBuf::from("/apps/../packages/qml"));
        let over = roots_with(apps, Some("/elsewhere/qml".into()));
        assert_eq!(over.bricks, PathBuf::from("/elsewhere/qml"));
        assert_eq!(over.shell, plain.shell);
        assert_eq!(roots_with(apps, Some("".into())).bricks, plain.bricks);
    }

    #[test]
    fn the_device_is_a_phone_with_this_machines_name() {
        let device = device();
        assert_eq!(device.device_type, "mobile");
        assert!(device.label.starts_with("HAL-C2"), "{}", device.label);
        assert!(!device.os.is_empty());
    }
}
