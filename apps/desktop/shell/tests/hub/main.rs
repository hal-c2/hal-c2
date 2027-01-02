//! The hub controllers (toasts, menus, keybindings and commands, settings,
//! quit, alerts) driven as the bricks and the other controllers drive them,
//! headless, against a fake MC and a virtual clock.

#[path = "../common/mod.rs"]
mod common;

mod agents_panel;
mod alerts;
mod alerts_parity_prop;
mod answer_comments_prop;
mod approval_reply_prop;
mod archived_threads;
mod archived_threads_prop;
mod attachment_viewer_brick;
mod attachment_viewer_parity_prop;
mod aws;
mod backdrop_prop;
mod background_activity;
mod client_activity;
mod client_activity_prop;
mod cluster;
mod commands;
mod composer;
mod composer_brick;
mod composer_cutoff_prop;
mod composer_folder_skills_parity_prop;
mod composer_missing;
mod composer_options_parity_prop;
mod composer_paste_prop;
mod composer_prop;
mod composer_queue;
mod composer_queue_actions_parity_prop;
mod composer_queue_prop;
mod composer_queued_edit_parity_prop;
mod composer_regression_parity;
mod composer_selection_prop;
mod composer_suggestions_parity_prop;
mod composer_suggestions_prop;
mod connection_health;
mod connection_notice_places;
mod connections;
mod controls_prop;
mod desktop_update_requests_prop;
mod desktop_updater_parity_prop;
mod device_settings;
mod diagnostics;
mod draft_cluster_parity_prop;
mod draft_cluster_regression_parity;
mod environment_settings_prop;
mod file_actions;
mod flows_parity_prop;
mod git;
mod glass_shell;
mod identity;
mod kept_models_prop;
mod keybindings;
mod keybindings_parity_prop;
mod keybindings_regression_parity;
mod late_store;
mod layout;
mod layout_prop;
mod leftovers;
mod limit_recovery;
mod limit_recovery_prop;
mod lineage;
mod link_intake_prop;
mod markdown_brick;
mod mc_plugin;
mod mc_plugin_parity;
mod menus;
mod mermaid_parity_prop;
mod models_placement_prop;
mod navigation;
mod navigation_prop;
mod notice_stack_parity_prop;
mod onboarding;
mod one_side_column_prop;
mod overlay;
mod page;
mod palette;
mod palette_search_prop;
mod palette_threads_prop;
mod panel;
mod panel_bodies;
mod plan;
mod plan_save_parity_prop;
mod plugin;
mod plugin_part;
mod plugin_reach;
mod project_actions;
mod project_clone;
mod project_favicon_parity_prop;
mod project_settings;
mod projects;
mod prompt_links_prop;
mod provider_models_prop;
mod provider_notice_parity_prop;
mod provider_settings;
mod provider_update_notice;
mod provider_variables_prop;
mod pull_request_link_previews_parity_prop;
mod pull_request_list;
mod pull_request_parity;
mod pull_request_thread;
mod pull_request_thread_links_parity_prop;
mod pull_request_thread_parity_prop;
mod quit;
mod quit_parity_prop;
mod rewind;
mod right_panel_parity_prop;
mod runtime;
mod scheduled_tasks;
mod scripted_run;
mod server_updates_parity_prop;
mod settings;
mod settings_arrival_prop;
mod settings_routes_parity_prop;
mod shell_examples;
mod shell_layouts;
mod shell_layouts_prop;
mod shell_runtime_parity;
mod sidebar_row;
mod simple_pages;
mod slack;
mod slack_parity_prop;
mod snap_shot;
mod snap_shot_parity_prop;
mod snap_shot_prop;
mod snap_shot_take_over_prop;
mod snooze_menus;
mod snooze_options_prop;
mod source_control;
mod terminals;
mod theme;
mod theme_prop;
mod thread_find;
mod thread_find_prop;
mod thread_notice_prop;
mod thread_notice_snooze_prop;
mod threads;
mod timeline_brick;
mod toasts;
mod toasts_regression_parity;
mod turn_requests;
mod usage;
mod usage_merge_prop;
mod usage_reset_prop;
mod windows;
mod windows_prop;
mod workspace;
mod workspace_files;
mod workspace_open_here_prop;
mod workspace_rename_prop;
mod workspace_trust_prop;
mod worktree_setup;

use std::cell::RefCell;
use std::rc::Rc;

use common::FakeMc;
use hal_c2_shell::Launch;
use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::json::Json;
use ljos::App;
use ljos::item::{MouseButtons, PointerEvent};
use ljos::keys::KeyEvent;
use ljos::prelude::Engine;
use ljos::testing::TestWindow;

/// A started shell with no QML, its clock virtual from the start: the
/// clock of a test window that shows nothing until [`Hub::window`].
pub struct Hub {
    pub engine: Engine,
    test_window: Rc<RefCell<TestWindow>>,
    pub mc: Rc<FakeMc>,
}

impl Drop for Hub {
    fn drop(&mut self) {
        self.mc.gone();
    }
}

impl Default for Hub {
    fn default() -> Hub {
        Hub::new()
    }
}

impl Hub {
    pub fn new() -> Hub {
        Hub::with(Launch::default())
    }

    /// A hub that follows the cluster: the shell store is installed and the
    /// controllers wait for the first `shell` frame, which the test sends.
    pub fn clustered() -> Hub {
        Hub::with(Launch {
            mc_origin: Some("http://127.0.0.1:1".into()),
            ..Launch::default()
        })
    }

    /// A hub whose MC runs on this machine: reached on loopback, its
    /// environment (env-1) described by the first `shell` frame, so apps the
    /// shell starts start through it (`this_machine::hosts`).
    pub fn here(launch: Launch) -> Hub {
        let hub = Hub::with(Launch {
            mc_origin: launch
                .mc_origin
                .clone()
                .or_else(|| Some("http://127.0.0.1:1".into())),
            ..launch
        });
        hub.mc.set_ready(&hub.engine, true);
        hub.mc.frame(
            &hub.engine,
            "shell",
            "",
            serde_json::json!({"t": "shell", "mcs": [
                {"mc": "a", "online": true, "epoch": "e", "rev": 1,
                 "environment": {"environmentId": "env-1"}},
            ], "rows": []}),
        );
        hub
    }

    pub fn with(launch: Launch) -> Hub {
        let engine = App::new("test")
            .register(hal_c2_shell::register)
            .build_engine();
        // Before the shell starts, for its timers to start on the window's clock.
        let test_window = Rc::new(RefCell::new(ljos::testing::TestWindow::new(
            &engine, 100.0, 100.0,
        )));
        let mc = Rc::new(FakeMc::default());
        hal_c2_shell::start(&engine, &launch, mc.clone());
        Hub {
            engine,
            test_window,
            mc,
        }
    }

    /// Ends the shell as a finished test does, and checks nothing of it
    /// stays. Every controller's state holds the MC client, so while one is
    /// kept, so is the client, and the settings' watcher thread with it.
    pub fn ends(self) {
        let (engine, mc) = (self.engine.downgrade(), Rc::downgrade(&self.mc));
        drop(self);
        assert!(engine.upgrade().is_none(), "the engine is kept");
        assert_eq!(mc.strong_count(), 0, "the MC client is kept");
    }

    /// Gives every `Window` made from here on a platform window of its own,
    /// as the app's shell does: a window's popups find their overlay in it.
    /// Unhosted, the `Window` a ShellLoader shows stays an item of the
    /// loader, and `parent: Overlay.overlay` reads null.
    pub fn hosted(self) -> Hub {
        ljos_controls::WindowSystem::of(&self.engine).set_host(|| {});
        self
    }

    pub fn published(&self, key: &str) -> Json {
        Bridge::of(&self.engine)
            .published(&self.engine, key)
            .unwrap_or(Json::Null)
    }

    pub fn dispatch(&self, action: &str, payload: Json) {
        Bridge::of(&self.engine).dispatch(&self.engine, action, payload);
    }

    /// Moves the clock on by `ms`, running each timer as it falls due.
    pub fn advance(&self, ms: u64) {
        self.test_window
            .borrow_mut()
            .advance(ms)
            .expect("the hub comes to rest");
    }

    /// The hub's window with an empty item in it, for key events given as
    /// a window is given them: the application's key filters see them first.
    pub fn window(&self) -> Window {
        let source = common::compile(&[("Window", "import QtQuick\nItem {}")], &[]);
        let root = Bridge::main(&self.engine)
            .in_scope(&self.engine, || {
                ljos::create_root(&self.engine, source, "Window")
            })
            .expect("the window");
        self.test_window.borrow_mut().show(root).expect("a root");
        Window(self.test_window.clone())
    }

    /// The hub's window showing `root` of `source` (QML compiled in the
    /// test, as `common::compile` or with the checkout's bricks).
    pub fn show(&self, source: ljos::MapSource, root: &str) -> (ljos::prelude::ObjectId, Window) {
        let root = Bridge::main(&self.engine)
            .in_scope(&self.engine, || {
                ljos::create_root(&self.engine, source, root)
            })
            .expect("the root");
        self.test_window.borrow_mut().show(root).expect("a root");
        (root, Window(self.test_window.clone()))
    }

    /// Runs `f` on the controller `C`, as another controller would.
    pub fn with_controller<C: hal_c2_shell::controller::Controller, R>(
        &self,
        f: impl FnOnce(&mut C, &Engine) -> R,
    ) -> R {
        hal_c2_shell::controller::with::<C, R>(&self.engine, f).expect("the controller is free")
    }
}

/// The hub's window ([`Hub::window`], [`Hub::show`]).
pub struct Window(Rc<RefCell<TestWindow>>);

impl Window {
    /// Gives the window `ev`; true when something kept it.
    pub fn key(&self, ev: &KeyEvent) -> bool {
        self.0.borrow_mut().key(ev)
    }

    /// Moves the pointer to (`x`, `y`) in the window with no button held:
    /// hover. Whether something took it.
    pub fn hover(&self, x: f64, y: f64) -> bool {
        let mut window = self.0.borrow_mut();
        let now = window.now();
        window.pointer(&PointerEvent::moved(x, y, MouseButtons::empty(), now))
    }

    /// Gives the window a size.
    pub fn resize(&self, width: f64, height: f64) {
        self.0
            .borrow_mut()
            .resize(width, height)
            .expect("the window takes the size");
    }

    /// Presses and releases the left button at (`x`, `y`) in the window.
    pub fn click(&self, x: f64, y: f64) {
        let mut window = self.0.borrow_mut();
        let now = window.now();
        window.pointer(&PointerEvent::press(x, y, now));
        window.pointer(&PointerEvent::release(x, y, now));
    }

    /// Gives the window a wheel or touchpad event; true when something
    /// used it.
    pub fn wheel(&self, ev: &ljos::item::WheelEvent) -> bool {
        self.0.borrow_mut().wheel(ev)
    }

    /// The time on the window's clock, for the events given it.
    pub fn now(&self) -> ljos::prelude::Time {
        self.0.borrow().now()
    }
}
