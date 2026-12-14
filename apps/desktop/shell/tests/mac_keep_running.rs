//! Headless close-and-reopen tests for macOS keep-running-without-windows
//! behavior (S14).

mod common;

use std::rc::Rc;

use common::compile_roots;
use hal_c2_shell::Launch;
use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::commands::Commands;
use hal_c2_shell::controller::{self, MAIN, NEW_WINDOW};
use hal_c2_shell::controllers::quit::QuitController;
use hal_c2_shell::mc::Disconnected;
use hal_c2_shell::qml::Roots;
use ljos::App;
use ljos::prelude::{Application, Engine, ObjectId, Value};
use ljos::testing::TestWindow;
use serde_json::json;

struct ShellHarness {
    engine: Engine,
    test_window: TestWindow,
    root: ObjectId,
}

impl ShellHarness {
    /// Starts a headless shell with a real `ShellWindow` root attached to `MAIN`.
    fn start() -> Self {
        let compiled = compile_roots(&Roots::checkout());
        let engine = App::new("HAL-C2")
            .quit_on_last_window_closed(false)
            .register(hal_c2_shell::register)
            .source(compiled.source)
            .build_engine();
        let mut test_window = TestWindow::new(&engine, 1280.0, 820.0);
        hal_c2_shell::start(
            &engine,
            &Launch::default(),
            Rc::new(Disconnected::default()),
        );
        let root = Bridge::main(&engine)
            .in_scope(&engine, || {
                engine.create_from_url("HalC2/Bricks/ShellWindow.qml", None, Vec::new())
            })
            .expect("ShellWindow is created");
        controller::attach_root(&engine, MAIN, root);
        test_window.advance(0).expect("shell settles");
        Self {
            engine,
            test_window,
            root,
        }
    }

    fn flush(&mut self) {
        self.test_window.advance(0).expect("shell settles");
    }

    /// Simulates the user clicking the window's close button: `closing` fires,
    /// then the window hides.
    fn close_root(&mut self) {
        self.engine
            .emit_by_name(self.root, "closing", &[Value::Null])
            .expect("closing signal");
        self.engine
            .write_by_name(self.root, "visible", Value::Bool(false))
            .expect("hide root");
        self.flush();
    }

    fn is_visible(&self) -> bool {
        matches!(
            self.engine.read_by_name(self.root, "visible"),
            Value::Bool(true)
        )
    }
}

/// Closing the last window on macOS keeps the app running (does not quit) and
/// clicking the Dock icon (`reopened(false)`) shows or unminimizes the window.
#[test]
fn closing_last_window_keeps_running_on_mac_and_dock_reopens() {
    let mut shell = ShellHarness::start();
    controller::set_keep_running_on_close(&shell.engine, true);

    let app = shell
        .engine
        .singleton::<Application>()
        .expect("Application");
    assert_eq!(
        shell
            .engine
            .read(app, Application::QUIT_ON_LAST_WINDOW_CLOSED.index),
        Value::Bool(false)
    );
    assert!(shell.is_visible());

    // Close the sole window: the app stays alive and keeps the window's state.
    shell.close_root();
    assert!(
        !shell.engine.quit_requested(),
        "macOS must not quit on last window close"
    );
    assert!(!shell.is_visible());
    assert_eq!(controller::windows(&shell.engine), vec![MAIN]);

    // Dock click while windows are already visible (`true`) does nothing.
    shell
        .engine
        .emit_by_name(app, "reopened", &[Value::Bool(true)])
        .expect("reopened(true)");
    assert!(!shell.is_visible());

    // Dock click with no visible windows (`false`) reopens the window.
    shell
        .engine
        .emit_by_name(app, "reopened", &[Value::Bool(false)])
        .expect("reopened(false)");
    assert!(shell.is_visible());

    // Reopening also unminimizes a minimized window (Window.Minimized == 3).
    shell
        .engine
        .invoke_by_name(shell.root, "showMinimized", &[])
        .expect("minimize");
    assert_eq!(
        shell
            .engine
            .read_by_name(shell.root, "visibility")
            .to_number() as i32,
        3
    );
    shell
        .engine
        .emit_by_name(app, "reopened", &[Value::Bool(false)])
        .expect("reopened(false) from minimized");
    assert_ne!(
        shell
            .engine
            .read_by_name(shell.root, "visibility")
            .to_number() as i32,
        3
    );
    assert!(shell.is_visible());
}

/// On macOS, reopening after closing the last window works via `window.new`
/// (⌘N / File ▸ New Window), `chat.new` (⌘N / New Thread), and `"raise"`
/// (second launch / notification click), while explicit quit still ends the app.
#[test]
fn closing_last_window_reopens_on_new_window_new_thread_and_raise() {
    let mut shell = ShellHarness::start();
    controller::set_keep_running_on_close(&shell.engine, true);
    controller::set_window_opener(&shell.engine, |engine, window| {
        let win = window
            .bridge
            .in_scope(engine, || {
                engine.create_from_url("HalC2/Bricks/ShellWindow.qml", None, Vec::new())
            })
            .expect("second ShellWindow");
        controller::attach_root(engine, &window.id, win);
    });

    // 1. Close sole window, then dispatch `window.new` -> reopens MAIN rather
    //    than spawning a duplicate second window next to a hidden one.
    shell.close_root();
    assert!(!shell.engine.quit_requested());
    assert!(!shell.is_visible());

    Bridge::main(&shell.engine).dispatch(&shell.engine, NEW_WINDOW, json!({}));
    shell.flush();
    assert!(shell.is_visible());
    assert_eq!(controller::windows(&shell.engine), vec![MAIN]);

    // 2. While MAIN is visible, `window.new` opens a genuine second window.
    Bridge::main(&shell.engine).dispatch(&shell.engine, NEW_WINDOW, json!({}));
    shell.flush();
    let windows = controller::windows(&shell.engine);
    assert_eq!(windows.len(), 2);
    let second_id = windows[1].clone();

    // Closing the second window tears it down without quitting.
    controller::close_window(&shell.engine, &second_id);
    shell.flush();
    assert!(!shell.engine.quit_requested());
    assert_eq!(controller::windows(&shell.engine), vec![MAIN]);

    // 3. Close sole window, then run `chat.new` (⌘N via Commands, as
    //    Keybindings and the menu bar do) -> reopens MAIN.
    shell.close_root();
    assert!(!shell.is_visible());
    assert!(!shell.engine.quit_requested());

    assert!(Commands::of(&shell.engine).run(&shell.engine, "chat.new"));
    shell.flush();
    assert!(shell.is_visible());

    // 4. Close sole window, then trigger a second launch (`open_folders`,
    //    which sends `window_command("raise")` to `ShellWindow.qml`) -> shows MAIN.
    shell.close_root();
    assert!(!shell.is_visible());
    assert!(!shell.engine.quit_requested());

    hal_c2_shell::open_folders(&shell.engine, &[]);
    shell.flush();
    assert!(shell.is_visible());

    // 5. Close sole window, then explicitly quit (⌘Q) -> requests quit cleanly.
    shell.close_root();
    assert!(!shell.engine.quit_requested());
    controller::with::<QuitController, _>(&shell.engine, |quit, engine| quit.quit(engine));
    shell.flush();
    assert!(shell.engine.quit_requested());
}

/// Off macOS (Linux / Windows), closing the last window still requests quit.
#[test]
fn closing_last_window_quits_off_mac() {
    let mut shell = ShellHarness::start();
    controller::set_keep_running_on_close(&shell.engine, false);

    shell.close_root();
    assert!(shell.engine.quit_requested());
}
