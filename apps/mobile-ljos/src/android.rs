//! The phone on Android: what GameActivity calls once the library is
//! loaded (`android.app.lib_name`), for each activity. The application
//! starts with the first and lives for the process; a later activity
//! only lends it a screen again (`ljos_shell::android::main`).
//!
//! The start-up is the desktop binary's ([`crate::start`]), over the
//! app's own files directory as its home. `ljos::run_android` takes only
//! a builder and its root, and the phone's setup needs the `Setup`
//! itself (its side streams and the user's QML reports), as
//! `App::run_with` gives it on a desktop: until Ljós has that form
//! (hal-c2/ljos-ui#968) this does the builder's part by hand, which is
//! the modules, the pack and the inspector. The user's QML over the pack
//! comes with it.

use ljos::android::AndroidApp;
use ljos::prelude::Engine;

use crate::start::{self, Start};

/// The application's thread has no worker messages of its own.
#[derive(Debug)]
enum Message {}

/// What GameActivity calls on its own thread for each activity.
#[unsafe(no_mangle)]
fn android_main(app: AndroidApp) {
    // The app's private files: no other app reads them, there is no
    // backup of them, and the system removes them with the app.
    let home = app.internal_data_path();
    ljos_shell::android::main::<Message, _>(app, move || {
        let config = ljos::ShellConfig::new("HAL-C2");
        let setup = move |setup: &mut ljos::Setup<'_, Message>| {
            let engine = setup.engine().clone();
            // Everything the engine logs goes to logcat: stderr goes
            // nowhere on Android.
            engine.set_log_handler(ljos_shell::android::log_entry);
            // `ljos android run --mcp` asks for it through the activity,
            // a debug package only.
            match ljos::mcp::Inspector::from_env() {
                Ok(Some(inspector)) => {
                    inspector.serve(setup)?;
                }
                Ok(None) => {}
                Err(e) => engine.warn(format!("LJOS_MCP: {e}")),
            }
            crate::register(&engine);
            let pack = crate::pack();
            ljos::register_pack_files(&engine, &pack);
            engine.set_component_source(pack);
            let mut start = Start::default();
            let home = home.ok_or("the system gave the app no files directory")?;
            start::set_home(&mut start.launch, home).map_err(|stranded| stranded.join("; "))?;
            if let Some(why) = start::browser_tabs() {
                say(
                    &engine,
                    &format!("browser tabs open in the system browser: {why}"),
                );
            }
            start::set_up(setup, &start, |_| {})
        };
        (config, setup)
    });
}

/// A line in the log, as the desktop binary says it on stderr. The
/// engine's log has no level below a warning for an application's own.
fn say(engine: &Engine, line: &str) {
    engine.warn(format!("hal-c2-mobile: {line}"));
}
