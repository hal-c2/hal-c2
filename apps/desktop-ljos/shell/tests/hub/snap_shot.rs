//! `snapShot`: capturing a window into the composer, and the page and setup
//! wizard around it (SnapShotController.cpp, features/source-control/
//! snap-shot.feature, features/settings/snap-shot.feature), against a fake
//! backend: nothing here captures a real screen.

use std::cell::RefCell;
use std::rc::Rc;

use hal_c2_shell::controllers::settings::Settings;
use hal_c2_shell::controllers::snap_shot::{SnapShot, deliver};
use hal_c2_shell::json::Json;
use hal_c2_shell::snap_shot::{Backend, Captured, Event, Mode, Session, Shortcut};
use image::RgbaImage;
use serde_json::json;

use crate::Hub;
use crate::composer::{launch_in, on_threads_with};
use crate::page::toasts;
use crate::workspace::{clustered, project, shell};

/// 2026-09-21T14:13:20Z.
const NOW_MS: f64 = 1_790_000_000_000.0;

/// What the fake desktop holds and was asked.
#[derive(Default)]
pub struct Desktop {
    pub session: Session,
    pub shortcut: Shortcut,
    /// Every call, in order: `probe`, `bind CTRL+SHIFT+2`, `release`, ...
    pub calls: Vec<String>,
    pub bound: Option<String>,
    /// What `capture()` answers at once.
    pub on_capture: Vec<Event>,
    /// What the backend's thread left, taken by `arrive()`.
    pub arrivals: Vec<Event>,
    pub on_probe: Vec<Event>,
    pub played: Vec<String>,
    pub timeouts: Vec<u64>,
}

pub struct Fake(pub Rc<RefCell<Desktop>>);

impl Backend for Fake {
    fn session(&self) -> Session {
        self.0.borrow().session.clone()
    }
    fn shortcut(&self) -> Shortcut {
        self.0.borrow().shortcut.clone()
    }
    fn probe(&mut self) -> Vec<Event> {
        let mut d = self.0.borrow_mut();
        d.calls.push("probe".into());
        std::mem::take(&mut d.on_probe)
    }
    fn bind(&mut self, trigger: &str) -> Vec<Event> {
        let mut d = self.0.borrow_mut();
        d.calls.push(format!("bind {trigger}"));
        d.bound = Some(trigger.to_owned());
        d.shortcut.pending = true;
        d.shortcut.registered = false;
        vec![Event::Changed]
    }
    fn release(&mut self) -> Vec<Event> {
        let mut d = self.0.borrow_mut();
        d.calls.push("release".into());
        d.bound = None;
        d.shortcut = Shortcut::default();
        vec![Event::Changed]
    }
    fn configure(&mut self) -> Vec<Event> {
        self.0.borrow_mut().calls.push("configure".into());
        Vec::new()
    }
    fn capture(&mut self) -> Vec<Event> {
        let mut d = self.0.borrow_mut();
        d.calls.push("capture".into());
        std::mem::take(&mut d.on_capture)
    }
    fn play(&mut self, sound: &str) {
        self.0.borrow_mut().played.push(sound.to_owned());
    }
    fn arrive(&mut self) -> Vec<Event> {
        std::mem::take(&mut self.0.borrow_mut().arrivals)
    }
    fn timeout(&mut self, token: u64) -> Vec<Event> {
        self.0.borrow_mut().timeouts.push(token);
        Vec::new()
    }
}

/// A portal session that is ready, on the desktop `desktop`.
pub fn portal(desktop: &str) -> Session {
    Session {
        ready: true,
        mode: Mode::Portal,
        backend: "screenshot-portal".into(),
        desktop: desktop.into(),
        ..Session::default()
    }
}

/// A window picture of 4 by 3, from `app` titled `title`.
pub fn window(app: &str, title: &str) -> Event {
    Event::Captured(Captured {
        image: RgbaImage::new(4, 3),
        app_name: app.into(),
        window_title: title.into(),
        context: hal_c2_shell::json::Json::Null,
    })
}

/// The shell showing thread t1 of project p1, with the fake as its desktop.
pub fn rig(test: &str, session: Session) -> (Hub, Rc<RefCell<Desktop>>) {
    let hub = on_threads_with(launch_in(test), &["t1"]);
    hub.engine.set_wall_clock_origin(Some(NOW_MS));
    let desktop = Rc::new(RefCell::new(Desktop {
        session,
        ..Desktop::default()
    }));
    install(&hub, &desktop);
    (hub, desktop)
}

pub fn install(hub: &Hub, desktop: &Rc<RefCell<Desktop>>) {
    let fake = Fake(desktop.clone());
    hub.with_controller::<SnapShot, _>(|c, e| c.set_backend(e, Box::new(fake)));
}

pub fn set(hub: &Hub, key: &str, value: Json) {
    Settings::of(&hub.engine).set(&hub.engine, key, value);
}

pub fn setting(hub: &Hub, key: &str) -> Json {
    Settings::of(&hub.engine)
        .setting(&hub.engine, key)
        .unwrap_or(Json::Null)
}

fn page(hub: &Hub) -> Json {
    hub.published("snapShot")
}

/// The chips of the shown composer.
pub fn chips(hub: &Hub) -> Vec<Json> {
    hub.published("composer")["attachments"]
        .as_array()
        .cloned()
        .unwrap_or_default()
}

/// The backend's thread reports `events`, and the window is woken for them.
pub fn arrive(hub: &Hub, desktop: &Rc<RefCell<Desktop>>, events: Vec<Event>) {
    desktop.borrow_mut().arrivals.extend(events);
    deliver(&hub.engine);
}

/// The capture shortcut chord ctrl+shift+2, as the page stores it.
pub fn chord() -> Json {
    json!({"key": "2", "metaKey": false, "ctrlKey": false, "shiftKey": true, "altKey": false,
        "modKey": true})
}

fn calls(desktop: &Rc<RefCell<Desktop>>) -> Vec<String> {
    desktop.borrow().calls.clone()
}

#[test]
fn the_page_waits_for_the_desktop_to_answer() {
    let (hub, _) = rig("checking", Session::default());
    assert_eq!(page(&hub)["status"], "Checking snapshots…");
    assert_eq!(page(&hub)["available"], false);
    // Setup cannot open before the desktop has been asked.
    hub.dispatch("snapShot.setup.open", json!({}));
    assert!(page(&hub)["wizard"].is_null());
    assert_eq!(setting(&hub, "snapShotEnabled"), json!(false));
}

#[test]
fn an_unsupported_session_says_why() {
    let (hub, _) = rig(
        "unsupported",
        Session {
            ready: true,
            message: "SnapShots require a Wayland session. X11 capture is not supported.".into(),
            ..Session::default()
        },
    );
    let page = page(&hub);
    assert_eq!(page["available"], false);
    assert_eq!(
        page["status"],
        "SnapShots require a Wayland session. X11 capture is not supported."
    );
    assert_eq!(page["rows"], false);
}

#[test]
fn opening_setup_is_the_opt_in_and_closing_it_unfinished_undoes_it() {
    let (hub, desktop) = rig("opt-in", portal("hyprland"));
    hub.dispatch("snapShot.enable", json!({"on": true}));
    assert_eq!(setting(&hub, "snapShotEnabled"), json!(true));
    let wizard = page(&hub)["wizard"].clone();
    assert_eq!(wizard["step"], "shortcut");
    assert_eq!(wizard["title"], "Set up snapshots for Hyprland");
    assert_eq!(wizard["closeLabel"], "Finish later");
    assert_eq!(page(&hub)["switchOn"], true);
    assert!(calls(&desktop).contains(&"probe".to_owned()));

    hub.dispatch("snapShot.setup.close", json!({"completed": false}));
    assert_eq!(setting(&hub, "snapShotEnabled"), json!(false));
    assert!(page(&hub)["wizard"].is_null());
    assert_eq!(page(&hub)["switchOn"], false);
}

#[test]
fn setup_stays_on_access_while_the_desktop_needs_attention() {
    let (hub, desktop) = rig(
        "attention",
        Session {
            message: "The desktop refused.".into(),
            ..portal("gnome")
        },
    );
    hub.dispatch("snapShot.enable", json!({"on": true}));
    // Not enabled until the user goes on from the access step.
    assert_eq!(setting(&hub, "snapShotEnabled"), json!(false));
    let wizard = page(&hub)["wizard"].clone();
    assert_eq!(wizard["step"], "access");
    assert_eq!(wizard["heading"], "Let's try that again");
    assert_eq!(wizard["details"], "The desktop refused.");
    assert_eq!(wizard["continueLabel"], "Try again");

    hub.dispatch("snapShot.setup.continue", json!({}));
    assert_eq!(setting(&hub, "snapShotEnabled"), json!(true));
    assert_eq!(page(&hub)["wizard"]["step"], "access");

    desktop.borrow_mut().session.message.clear();
    hub.dispatch("snapShot.setup.continue", json!({}));
    assert_eq!(page(&hub)["wizard"]["step"], "shortcut");
    hub.dispatch("snapShot.setup.back", json!({}));
    assert_eq!(page(&hub)["wizard"]["step"], "access");
}

#[test]
fn a_picker_desktop_asks_for_a_window_each_time() {
    let (hub, _) = rig(
        "picker",
        Session {
            backend: "picker".into(),
            ..portal("")
        },
    );
    hub.dispatch("snapShot.enable", json!({"on": true}));
    let wizard = page(&hub)["wizard"].clone();
    assert_eq!(wizard["step"], "access");
    assert_eq!(wizard["heading"], "Choose a window each time");
    assert_eq!(
        page(&hub)["description"],
        "Automatic capture isn't available here. Choose a window instead."
    );
}

#[test]
fn a_recorded_shortcut_is_checked_saved_and_bound() {
    // Hyprland and Niri keep the binding in their own config; elsewhere a
    // portal binds what HAL-C2 records.
    let (hub, desktop) = rig("record", portal("gnome"));
    hub.dispatch("snapShot.enable", json!({"on": true}));
    // The saved pair cannot be bound on a portal.
    assert!(desktop.borrow().bound.is_none());
    assert_eq!(
        page(&hub)["shortcut"]["status"],
        "Try a shortcut such as Ctrl+Shift+2."
    );

    hub.dispatch("snapShot.record.start", json!({}));
    assert_eq!(page(&hub)["shortcut"]["keys"], "Press shortcut…");
    assert_eq!(
        page(&hub)["shortcut"]["status"],
        "Press your shortcut. Esc cancels."
    );
    // Both Shift keys make a pair, which a portal refuses.
    for code in ["ShiftLeft", "ShiftRight"] {
        hub.dispatch(
            "snapShot.record.modifier",
            json!({"modifier": "shift", "code": code, "down": true}),
        );
    }
    assert_eq!(
        page(&hub)["shortcut"]["status"],
        "Add a letter, number, or function key to your shortcut."
    );
    assert_eq!(page(&hub)["shortcut"]["canSave"], false);

    // Ctrl+Shift+2, as Qt reports the press.
    hub.dispatch(
        "snapShot.record.key",
        json!({"key": 0x32, "modifiers": 0x0400_0000 | 0x0200_0000}),
    );
    let shortcut = page(&hub)["shortcut"].clone();
    assert_eq!(shortcut["recording"], false);
    assert_eq!(shortcut["keys"], "Ctrl+Shift+2");
    assert_eq!(shortcut["status"], "Ready to save.");
    assert_eq!(shortcut["canSave"], true);
    assert_eq!(page(&hub)["wizard"]["doneLabel"], "Save and finish");

    hub.dispatch("snapShot.setup.done", json!({}));
    assert_eq!(setting(&hub, "snapShotShortcut")["key"], "2");
    assert_eq!(desktop.borrow().bound.as_deref(), Some("CTRL+SHIFT+2"));
    // The desktop's prompt is still open, which setup accepts.
    assert!(page(&hub)["wizard"].is_null());
    assert_eq!(page(&hub)["status"], "Waiting for shortcut permission");
}

#[test]
fn a_shortcut_the_system_or_the_app_uses_cannot_be_saved() {
    let (hub, _) = rig("conflicts", portal("gnome"));
    hub.dispatch("snapShot.enable", json!({"on": true}));
    hub.dispatch("snapShot.record.start", json!({}));
    // Ctrl+C alone: the terminals' interrupt.
    hub.dispatch(
        "snapShot.record.key",
        json!({"key": 0x43, "modifiers": 0x0400_0000}),
    );
    assert_eq!(
        page(&hub)["shortcut"]["status"],
        "This shortcut is Copy in most apps."
    );
    assert_eq!(page(&hub)["shortcut"]["canSave"], false);
    hub.dispatch("snapShot.shortcut.save", json!({}));
    assert_eq!(setting(&hub, "snapShotShortcut")["kind"], "both-shift-keys");

    // A key HAL-C2 binds itself (the palette's Ctrl+K).
    hub.dispatch("snapShot.record.start", json!({}));
    hub.dispatch(
        "snapShot.record.key",
        json!({"key": 0x4b, "modifiers": 0x0400_0000}),
    );
    let status = page(&hub)["shortcut"]["status"]
        .as_str()
        .unwrap()
        .to_owned();
    assert!(
        status.starts_with("HAL-C2 already uses this for"),
        "{status}"
    );

    hub.dispatch("snapShot.shortcut.discard", json!({}));
    assert_eq!(page(&hub)["shortcut"]["changed"], false);
}

#[test]
fn escape_stops_recording_and_a_press_while_recording_is_not_a_capture() {
    let (hub, desktop) = rig("escape", portal("hyprland"));
    set(&hub, "snapShotEnabled", json!(true));
    hub.dispatch("snapShot.record.start", json!({}));
    arrive(&hub, &desktop, vec![Event::Activated]);
    assert!(!calls(&desktop).contains(&"capture".to_owned()));
    hub.dispatch(
        "snapShot.record.key",
        json!({"key": 0x0100_0000, "modifiers": 0}),
    );
    assert_eq!(page(&hub)["shortcut"]["recording"], false);
    arrive(&hub, &desktop, vec![Event::Activated]);
    assert!(calls(&desktop).contains(&"capture".to_owned()));
}

#[test]
fn the_toggles_and_the_sound_are_device_settings() {
    let (hub, desktop) = rig("toggles", portal("niri"));
    let page0 = page(&hub);
    assert_eq!(
        page0["accessibility"]["status"],
        "This desktop only provides a screenshot."
    );
    assert_eq!(page0["accessibility"]["checked"], false);
    assert_eq!(
        page0["flash"]["status"],
        "Capture effects aren't available on Niri."
    );
    assert_eq!(page0["sound"]["value"], "soft-pop");
    assert_eq!(page0["sound"]["label"], "Whoosh (Default)");

    hub.dispatch("snapShot.sound", json!({"value": "camera-shutter"}));
    assert_eq!(page(&hub)["sound"]["label"], "Click");
    hub.dispatch("snapShot.sound", json!({"value": "off"}));
    assert_eq!(page(&hub)["sound"]["value"], "off");
    assert_eq!(setting(&hub, "snapShotPlaySound"), json!(false));
    hub.dispatch("snapShot.set", json!({"key": "flash", "value": false}));
    assert_eq!(setting(&hub, "snapShotFlash"), json!(false));
    hub.dispatch("snapShot.set", json!({"key": "nothing", "value": true}));
    hub.dispatch("snapShot.sound.play", json!({"sound": "camera-shutter"}));
    assert_eq!(desktop.borrow().played, ["camera-shutter"]);
}

#[test]
fn the_shortcut_is_bound_only_while_capture_is_on() {
    let (hub, desktop) = rig("binding", portal("hyprland"));
    set(&hub, "snapShotShortcut", chord());
    assert!(desktop.borrow().bound.is_none());
    set(&hub, "snapShotEnabled", json!(true));
    assert_eq!(desktop.borrow().bound.as_deref(), Some("CTRL+SHIFT+2"));
    let binds = calls(&desktop)
        .iter()
        .filter(|c| c.starts_with("bind"))
        .count();
    // Following again changes nothing.
    set(&hub, "snapShotFlash", json!(false));
    assert_eq!(
        calls(&desktop)
            .iter()
            .filter(|c| c.starts_with("bind"))
            .count(),
        binds
    );
    hub.dispatch("snapShot.enable", json!({"on": false}));
    assert!(desktop.borrow().bound.is_none());
    assert_eq!(page(&hub)["enabled"], false);
}

/// The capture shortcut chord ctrl+shift+3: not the Hyprland fallback
/// (ctrl+shift+2), so a binding of it is the saved shortcut's.
pub fn chord3() -> Json {
    json!({"key": "3", "metaKey": false, "ctrlKey": false, "shiftKey": true, "altKey": false,
        "modKey": true})
}

/// The snapshot plugin's listing on env-1 as its MC publishes it: every
/// declared default merged under what was saved (`saved`), and whether
/// its permissions were ever granted.
pub fn snapshot_entry(status: &str, saved: Json, granted: bool) -> Json {
    let mut settings = json!({
        "enabled": false, "includeAccessibility": true,
        "shortcut": {"kind": "both-shift-keys"}, "playSound": true,
        "sound": "soft-pop", "flash": true, "animations": true,
    });
    for (key, value) in saved.as_object().cloned().unwrap_or_default() {
        settings[key] = value;
    }
    json!({
        "id": "snapshot", "name": "Snap Shot", "status": status,
        "settings": settings,
        "settingsSchema": [
            {"key": "enabled", "type": "boolean", "default": false},
            {"key": "includeAccessibility", "type": "boolean", "default": true},
            {"key": "shortcut", "type": "object", "default": {"kind": "both-shift-keys"}},
            {"key": "playSound", "type": "boolean", "default": true},
            {"key": "sound", "type": "choice", "default": "soft-pop"},
            {"key": "flash", "type": "boolean", "default": true},
            {"key": "animations", "type": "boolean", "default": true},
        ],
        "permissions": [
            {"id": "globalShortcuts", "label": "globalShortcuts", "granted": granted},
            {"id": "drafts:attach", "label": "drafts:attach", "granted": granted},
        ],
        "contributes": {
            "globalShortcuts": [{"id": "capture", "label": "Capture", "action": "capture"}],
            "attachToDraft": true,
        },
    })
}

fn list(hub: &Hub, entry: Json) {
    list_on(hub, "env-1", entry);
}

/// `environment`'s MC lists the snapshot plugin as `entry`.
pub fn list_on(hub: &Hub, environment: &str, entry: Json) {
    hub.mc.frame(
        &hub.engine,
        "plugins",
        environment,
        json!({"t": "plugins", "plugins": [entry]}),
    );
    hub.with_controller::<SnapShot, _>(|c, e| c.follow_now(e));
}

fn list_snapshot(hub: &Hub, status: &str) {
    list(
        hub,
        snapshot_entry(status, json!({"enabled": true, "shortcut": chord3()}), true),
    );
}

/// The MC's settings document on env-1, with `saved` as what the snapshot
/// plugin has saved (`plugins.snapshot.settings`, no defaults).
fn document(hub: &Hub, saved: Json) {
    document_on(hub, "env-1", saved);
}

/// The settings document of `environment`'s MC, as `document` gives env-1's.
pub fn document_on(hub: &Hub, environment: &str, saved: Json) {
    let settings = json!({"plugins": {"snapshot": {"settings": saved}}});
    hub.mc.frame(
        &hub.engine,
        "config",
        environment,
        json!({"t": "config", "config": {"settings": {}}}),
    );
    while let Some(index) = hub.mc.pending_on(environment, "hal-c2.readSettings") {
        hub.mc.reply(
            &hub.engine,
            index,
            Ok(json!({"settings": settings, "version": 1})),
        );
    }
    hub.with_controller::<SnapShot, _>(|c, e| c.follow_now(e));
}

/// The payloads of every call to `method`.
fn sent(hub: &Hub, method: &str) -> Vec<Json> {
    hub.mc
        .calls
        .borrow()
        .iter()
        .filter(|(_, m, _)| m == method)
        .map(|(_, _, payload)| payload.clone())
        .collect()
}

#[test]
fn the_plugin_governs_capture_while_the_mc_lists_it() {
    let (hub, desktop) = rig("plugin-governs", portal("hyprland"));
    // No plugin listed yet: the device rows govern, and capture is off.
    assert!(desktop.borrow().bound.is_none());
    list_snapshot(&hub, "running");
    // The listing's own shortcut, not the fallback.
    assert_eq!(desktop.borrow().bound.as_deref(), Some("CTRL+SHIFT+3"));
    // Turning the plugin off releases the shortcut even though its own
    // capture switch is still on.
    list_snapshot(&hub, "disabled");
    assert!(desktop.borrow().bound.is_none());
}

#[test]
fn the_device_rows_move_to_a_fresh_plugin_once_the_mc_takes_them() {
    let (hub, desktop) = rig("take-over", portal("hyprland"));
    set(&hub, "snapShotShortcut", chord3());
    set(&hub, "snapShotFlash", json!(false));
    set(&hub, "snapShotEnabled", json!(true));
    // A fresh MC lists the plugin off, with only its declared defaults. The
    // take-over waits on its settings document, which says nothing is saved.
    list(&hub, snapshot_entry("disabled", json!({}), false));
    assert!(sent(&hub, "plugins.saveSettings").is_empty());
    document(&hub, json!({}));
    let saves = sent(&hub, "plugins.saveSettings");
    assert_eq!(saves.len(), 1);
    // It fills only what the MC holds nothing for when it takes it, so a
    // save from another client in between keeps its value.
    assert_eq!(saves[0]["fillMissing"], true);
    let moved = &saves[0]["settings"];
    assert_eq!(moved["enabled"], true);
    assert_eq!(moved["shortcut"], chord3());
    assert_eq!(moved["flash"], false);
    assert_eq!(moved["sound"], "soft-pop");
    // Nothing is turned on before the settings are saved, and the rows
    // stay until the MC has both.
    assert!(sent(&hub, "plugins.enable").is_empty());
    hub.mc
        .answer(&hub.engine, "plugins.saveSettings", Ok(json!(null)));
    assert_eq!(
        sent(&hub, "plugins.enable"),
        [json!({"id": "snapshot", "acceptPermissions": ["globalShortcuts", "drafts:attach"]})]
    );
    assert_eq!(setting(&hub, "snapShotEnabled"), json!(true));
    hub.mc
        .answer(&hub.engine, "plugins.enable", Ok(json!(null)));
    assert_eq!(setting(&hub, "snapShotEnabled"), json!(false));
    assert_ne!(setting(&hub, "snapShotShortcut"), chord3());
    // The plugin runs with what moved, and governs.
    list(
        &hub,
        snapshot_entry(
            "running",
            json!({"enabled": true, "shortcut": chord3(), "flash": false}),
            true,
        ),
    );
    assert_eq!(desktop.borrow().bound.as_deref(), Some("CTRL+SHIFT+3"));
    assert_eq!(sent(&hub, "plugins.saveSettings").len(), 1);
}

#[test]
fn a_refused_take_over_keeps_the_device_rows_and_is_offered_again() {
    let (hub, _) = rig("take-over-refused", portal("hyprland"));
    set(&hub, "snapShotShortcut", chord3());
    set(&hub, "snapShotEnabled", json!(true));
    document(&hub, json!({}));
    list(&hub, snapshot_entry("disabled", json!({}), false));
    hub.mc.answer(
        &hub.engine,
        "plugins.saveSettings",
        Err(hal_c2_shell::mc::McError::new(
            "settings.json cannot be read",
        )),
    );
    assert!(sent(&hub, "plugins.enable").is_empty());
    assert_eq!(setting(&hub, "snapShotShortcut"), chord3());
    // The next listing offers them again; a refused enable keeps them too.
    list(&hub, snapshot_entry("disabled", json!({}), false));
    let saves = sent(&hub, "plugins.saveSettings");
    assert_eq!(saves.len(), 2);
    hub.mc
        .answer(&hub.engine, "plugins.saveSettings", Ok(json!(null)));
    hub.mc.answer(
        &hub.engine,
        "plugins.enable",
        Err(hal_c2_shell::mc::McError::new("Snap Shot cannot start")),
    );
    assert_eq!(setting(&hub, "snapShotEnabled"), json!(true));
    // The next listing offers it again: the MC holds what it took, as its
    // settings document now says, so what is left is turning the plugin
    // on, and the rows stay till then.
    document(&hub, saves[1]["settings"].clone());
    list(
        &hub,
        snapshot_entry("disabled", saves[1]["settings"].clone(), false),
    );
    assert_eq!(sent(&hub, "plugins.saveSettings").len(), 2);
    assert_eq!(sent(&hub, "plugins.enable").len(), 2);
    assert_eq!(setting(&hub, "snapShotEnabled"), json!(true));
    hub.mc
        .answer(&hub.engine, "plugins.enable", Ok(json!(null)));
    assert_eq!(setting(&hub, "snapShotEnabled"), json!(false));
}

#[test]
fn capture_stays_off_while_the_mc_that_listed_the_plugin_is_away() {
    let (hub, desktop) = rig("listing-gap", portal("hyprland"));
    // The device's old row has capture on; the plugin, which governs, has
    // it off.
    set(&hub, "snapShotShortcut", chord3());
    set(&hub, "snapShotEnabled", json!(true));
    document(&hub, json!({"enabled": false}));
    list(
        &hub,
        snapshot_entry("running", json!({"enabled": false}), true),
    );
    assert!(desktop.borrow().bound.is_none());
    // The MC goes away: its plugins are not known, but it did list the
    // plugin, so the old row does not turn capture back on.
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell.mc", "mc": "a", "online": false}),
    );
    hub.advance(0);
    hub.with_controller::<SnapShot, _>(|c, e| c.follow_now(e));
    assert!(desktop.borrow().bound.is_none());
    assert!(sent(&hub, "plugins.saveSettings").is_empty());
    assert!(sent(&hub, "plugins.enable").is_empty());
}

#[test]
fn a_plugin_the_user_turned_off_is_not_turned_back_on() {
    let (hub, desktop) = rig("take-over-off", portal("hyprland"));
    set(&hub, "snapShotShortcut", chord3());
    set(&hub, "snapShotEnabled", json!(true));
    document(&hub, json!({"enabled": true}));
    // It ran once (its permissions were granted), then was turned off.
    list(
        &hub,
        snapshot_entry("disabled", json!({"enabled": true}), true),
    );
    assert!(sent(&hub, "plugins.saveSettings").is_empty());
    assert!(sent(&hub, "plugins.enable").is_empty());
    assert!(desktop.borrow().bound.is_none());
}

#[test]
fn the_take_over_keeps_a_saved_default() {
    let (hub, _) = rig("take-over-saved-default", portal("hyprland"));
    set(&hub, "snapShotShortcut", chord3());
    set(&hub, "snapShotFlash", json!(false));
    set(&hub, "snapShotSound", json!("camera-shutter"));
    set(&hub, "snapShotEnabled", json!(true));
    // The plugin was never turned on, but its flash was saved on: the
    // value its listing would show for nothing saved, too.
    document(&hub, json!({"flash": true}));
    list(
        &hub,
        snapshot_entry("disabled", json!({"flash": true}), false),
    );
    let saves = sent(&hub, "plugins.saveSettings");
    assert_eq!(saves.len(), 1);
    // Only what was never saved moves: the MC keeps the rest as it is.
    assert_eq!(
        saves[0]["settings"],
        json!({
            "enabled": true,
            "shortcut": chord3(),
            "sound": "camera-shutter",
            "animations": true,
            "includeAccessibility": true,
            "playSound": true,
        })
    );
}

#[test]
fn the_take_over_keeps_what_was_saved_when_the_listing_is_older() {
    let (hub, _) = rig("take-over-older-listing", portal("hyprland"));
    set(&hub, "snapShotShortcut", chord3());
    set(&hub, "snapShotFlash", json!(false));
    set(&hub, "snapShotEnabled", json!(true));
    // The document says the flash was saved on; a listing from before that
    // save still shows it off. Neither the listing nor the device row
    // overwrites what was saved.
    document(&hub, json!({"flash": true}));
    list(
        &hub,
        snapshot_entry("disabled", json!({"flash": false}), false),
    );
    let saves = sent(&hub, "plugins.saveSettings");
    assert_eq!(saves.len(), 1);
    assert_eq!(saves[0]["settings"].get("flash"), None);
    assert_eq!(saves[0]["settings"]["shortcut"], chord3());
}

#[test]
fn capture_saved_off_on_the_plugin_is_not_taken_over() {
    let (hub, desktop) = rig("take-over-saved-off", portal("hyprland"));
    set(&hub, "snapShotShortcut", chord3());
    set(&hub, "snapShotEnabled", json!(true));
    document(&hub, json!({"enabled": false}));
    list(
        &hub,
        snapshot_entry("disabled", json!({"enabled": false}), false),
    );
    assert!(sent(&hub, "plugins.saveSettings").is_empty());
    assert!(sent(&hub, "plugins.enable").is_empty());
    assert!(desktop.borrow().bound.is_none());
}

#[test]
fn a_saved_setting_gives_way_to_the_listing_once_the_mc_has_it() {
    // A desktop with capture effects, so the flash toggle reads its value.
    let (hub, _) = rig(
        "pending",
        Session {
            feedback_available: true,
            ..portal("hyprland")
        },
    );
    list_snapshot(&hub, "running");
    assert_eq!(page(&hub)["flash"]["checked"], true);
    hub.dispatch("snapShot.set", json!({"key": "flash", "value": false}));
    // Read back at once, before the MC answers.
    assert_eq!(page(&hub)["flash"]["checked"], false);
    // The MC lists what it saved before it answers.
    list(
        &hub,
        snapshot_entry(
            "running",
            json!({"enabled": true, "shortcut": chord3(), "flash": false}),
            true,
        ),
    );
    hub.mc
        .answer(&hub.engine, "plugins.saveSettings", Ok(json!(null)));
    assert_eq!(page(&hub)["flash"]["checked"], false);
    // Another client turns the flash back on: the listing is what shows,
    // and a later save carries only what it changes.
    list(
        &hub,
        snapshot_entry(
            "running",
            json!({"enabled": true, "shortcut": chord3(), "flash": true}),
            true,
        ),
    );
    assert_eq!(page(&hub)["flash"]["checked"], true);
    hub.dispatch("snapShot.set", json!({"key": "animations", "value": false}));
    let saves = sent(&hub, "plugins.saveSettings");
    assert_eq!(
        saves.last().unwrap(),
        &json!({"id": "snapshot", "settings": {"animations": false}})
    );
}

#[test]
fn a_save_answered_before_its_listing_keeps_its_value() {
    let (hub, _) = rig(
        "pending-answer-first",
        Session {
            feedback_available: true,
            ..portal("hyprland")
        },
    );
    list_snapshot(&hub, "running");
    hub.dispatch("snapShot.set", json!({"key": "flash", "value": false}));
    // The answer comes before the listing of the change: the listing in
    // hand is older than the save, and does not show through.
    let taken = snapshot_entry(
        "running",
        json!({"enabled": true, "shortcut": chord3(), "flash": false}),
        true,
    );
    hub.mc
        .answer(&hub.engine, "plugins.saveSettings", Ok(taken.clone()));
    assert_eq!(page(&hub)["flash"]["checked"], false);
    list(&hub, taken);
    assert_eq!(page(&hub)["flash"]["checked"], false);
    // From that listing on, another client's change shows.
    list_snapshot(&hub, "running");
    assert_eq!(page(&hub)["flash"]["checked"], true);
}

#[test]
fn saves_go_one_at_a_time_and_the_next_carries_the_latest() {
    let (hub, _) = rig(
        "pending-queued",
        Session {
            feedback_available: true,
            ..portal("hyprland")
        },
    );
    list_snapshot(&hub, "running");
    hub.dispatch("snapShot.set", json!({"key": "flash", "value": false}));
    hub.dispatch("snapShot.set", json!({"key": "animations", "value": false}));
    hub.dispatch("snapShot.set", json!({"key": "flash", "value": true}));
    // One save is out; what changed meanwhile waits for its answer, and
    // reads back as the latest.
    assert_eq!(
        sent(&hub, "plugins.saveSettings"),
        [json!({"id": "snapshot", "settings": {"flash": false}})]
    );
    assert_eq!(page(&hub)["flash"]["checked"], true);
    assert_eq!(page(&hub)["animations"]["checked"], false);
    hub.mc
        .answer(&hub.engine, "plugins.saveSettings", Ok(json!(null)));
    // An answer to the older save does not undo the newer value, and the
    // next waits for the older one's listing.
    assert_eq!(page(&hub)["flash"]["checked"], true);
    assert_eq!(sent(&hub, "plugins.saveSettings").len(), 1);
    list(
        &hub,
        snapshot_entry(
            "running",
            json!({"enabled": true, "shortcut": chord3(), "flash": false}),
            true,
        ),
    );
    assert_eq!(page(&hub)["flash"]["checked"], true);
    let saves = sent(&hub, "plugins.saveSettings");
    assert_eq!(saves.len(), 2);
    assert_eq!(
        saves[1],
        json!({"id": "snapshot", "settings": {"animations": false, "flash": true}})
    );
}

#[test]
fn a_refused_take_over_is_tried_again_a_few_times() {
    let (hub, _) = rig("take-over-retry", portal("hyprland"));
    set(&hub, "snapShotShortcut", chord3());
    set(&hub, "snapShotEnabled", json!(true));
    document(&hub, json!({}));
    list(&hub, snapshot_entry("disabled", json!({}), false));
    let refuse = |hub: &Hub| {
        hub.mc.answer(
            &hub.engine,
            "plugins.saveSettings",
            Err(hal_c2_shell::mc::McError::new("busy")),
        )
    };
    refuse(&hub);
    for tries in 2..=4 {
        hub.advance(4_000);
        assert_eq!(sent(&hub, "plugins.saveSettings").len(), tries - 1);
        hub.advance(1_000);
        assert_eq!(sent(&hub, "plugins.saveSettings").len(), tries);
        refuse(&hub);
    }
    // Then it waits for the next listing.
    hub.advance(60_000);
    assert_eq!(sent(&hub, "plugins.saveSettings").len(), 4);
    assert_eq!(setting(&hub, "snapShotShortcut"), chord3());
    list(&hub, snapshot_entry("disabled", json!({}), false));
    assert_eq!(sent(&hub, "plugins.saveSettings").len(), 5);
}

/// The calls to `method` made on `environment`.
pub fn sent_on(hub: &Hub, environment: &str, method: &str) -> usize {
    hub.mc
        .calls
        .borrow()
        .iter()
        .filter(|(env, m, _)| env == environment && m == method)
        .count()
}

#[test]
fn a_take_over_refused_to_the_cap_is_tried_again_on_the_next_mc() {
    let (hub, _) = rig("take-over-next-mc", portal("hyprland"));
    set(&hub, "snapShotShortcut", chord3());
    set(&hub, "snapShotEnabled", json!(true));
    document(&hub, json!({}));
    list(&hub, snapshot_entry("disabled", json!({}), false));
    let refuse = |hub: &Hub, environment: &str| {
        hub.mc.answer_on(
            &hub.engine,
            environment,
            "plugins.saveSettings",
            Err(hal_c2_shell::mc::McError::new("busy")),
        )
    };
    // MC A refuses the first and its three retries: its budget is spent.
    refuse(&hub, "env-1");
    for tries in 2..=4 {
        hub.advance(5_000);
        assert_eq!(sent_on(&hub, "env-1", "plugins.saveSettings"), tries);
        refuse(&hub, "env-1");
    }
    hub.advance(60_000);
    assert_eq!(sent_on(&hub, "env-1", "plugins.saveSettings"), 4);

    // The device moves to MC B, which lists the plugin never turned on and
    // refuses the take-over too.
    *hub.mc.environment.borrow_mut() = Some("env-2".into());
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [
            {"mc": "a", "online": true, "epoch": "e", "rev": 1,
             "environment": {"environmentId": "env-1"}},
            {"mc": "b", "online": true, "epoch": "e", "rev": 1,
             "environment": {"environmentId": "env-2"}},
        ], "rows": []}),
    );
    hub.mc.set_ready(&hub.engine, false);
    hub.mc.set_ready(&hub.engine, true);
    hub.advance(0);
    document_on(&hub, "env-2", json!({}));
    list_on(&hub, "env-2", snapshot_entry("disabled", json!({}), false));
    assert_eq!(sent_on(&hub, "env-2", "plugins.saveSettings"), 1);
    refuse(&hub, "env-2");
    // B has its own budget: A's spent one does not stop its retries, each
    // on B's own timer and none left over from A.
    for tries in 2..=4 {
        hub.advance(4_000);
        assert_eq!(sent_on(&hub, "env-2", "plugins.saveSettings"), tries - 1);
        hub.advance(1_000);
        assert_eq!(sent_on(&hub, "env-2", "plugins.saveSettings"), tries);
        refuse(&hub, "env-2");
    }
    // Then B too waits for its next listing.
    hub.advance(60_000);
    assert_eq!(sent_on(&hub, "env-2", "plugins.saveSettings"), 4);
    assert_eq!(sent_on(&hub, "env-1", "plugins.saveSettings"), 4);
    assert!(sent(&hub, "plugins.enable").is_empty());
    assert_eq!(setting(&hub, "snapShotEnabled"), json!(true));
    list_on(&hub, "env-2", snapshot_entry("disabled", json!({}), false));
    assert_eq!(sent_on(&hub, "env-2", "plugins.saveSettings"), 5);
}

#[test]
fn a_late_refusal_from_the_mc_left_is_not_charged_to_the_next() {
    let (hub, _) = rig("take-over-late-refusal", portal("hyprland"));
    set(&hub, "snapShotShortcut", chord3());
    set(&hub, "snapShotEnabled", json!(true));
    document(&hub, json!({}));
    list(&hub, snapshot_entry("disabled", json!({}), false));
    assert_eq!(sent_on(&hub, "env-1", "plugins.saveSettings"), 1);

    // The device moves to MC B while A has the take-over: B waits for it.
    *hub.mc.environment.borrow_mut() = Some("env-2".into());
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [
            {"mc": "a", "online": true, "epoch": "e", "rev": 1,
             "environment": {"environmentId": "env-1"}},
            {"mc": "b", "online": true, "epoch": "e", "rev": 1,
             "environment": {"environmentId": "env-2"}},
        ], "rows": []}),
    );
    hub.mc.set_ready(&hub.engine, false);
    hub.mc.set_ready(&hub.engine, true);
    hub.advance(0);
    document_on(&hub, "env-2", json!({}));
    list_on(&hub, "env-2", snapshot_entry("disabled", json!({}), false));
    assert_eq!(sent_on(&hub, "env-2", "plugins.saveSettings"), 0);

    // A refuses it late: B is charged nothing and offered it at once.
    let refuse = |hub: &Hub, environment: &str| {
        hub.mc.answer_on(
            &hub.engine,
            environment,
            "plugins.saveSettings",
            Err(hal_c2_shell::mc::McError::new("busy")),
        )
    };
    refuse(&hub, "env-1");
    assert_eq!(sent_on(&hub, "env-2", "plugins.saveSettings"), 1);
    // B's own refusals get all three retries, and none goes to A.
    refuse(&hub, "env-2");
    for tries in 2..=4 {
        hub.advance(5_000);
        assert_eq!(sent_on(&hub, "env-2", "plugins.saveSettings"), tries);
        refuse(&hub, "env-2");
    }
    hub.advance(60_000);
    assert_eq!(sent_on(&hub, "env-2", "plugins.saveSettings"), 4);
    assert_eq!(sent_on(&hub, "env-1", "plugins.saveSettings"), 1);
    assert_eq!(setting(&hub, "snapShotEnabled"), json!(true));
}

#[test]
fn a_row_changed_while_the_take_over_was_out_keeps_its_value() {
    let (hub, _) = rig("take-over-late", portal("hyprland"));
    set(&hub, "snapShotShortcut", chord3());
    set(&hub, "snapShotEnabled", json!(true));
    document(&hub, json!({}));
    list(&hub, snapshot_entry("disabled", json!({}), false));
    hub.mc
        .answer(&hub.engine, "plugins.saveSettings", Ok(json!(null)));
    // The shortcut changes on the device before the MC turns the plugin on.
    set(&hub, "snapShotShortcut", chord());
    hub.mc
        .answer(&hub.engine, "plugins.enable", Ok(json!(null)));
    assert_eq!(setting(&hub, "snapShotShortcut"), chord());
    assert_eq!(setting(&hub, "snapShotEnabled"), json!(false));
}

#[test]
fn capture_switched_off_while_the_take_over_is_out_stays_off() {
    let (hub, desktop) = rig("take-over-then-off", portal("hyprland"));
    set(&hub, "snapShotShortcut", chord3());
    set(&hub, "snapShotEnabled", json!(true));
    document(&hub, json!({}));
    list(&hub, snapshot_entry("disabled", json!({}), false));
    let saves = sent(&hub, "plugins.saveSettings");
    assert_eq!(saves.len(), 1);
    assert_eq!(saves[0]["settings"]["enabled"], true);
    // The user switches capture off while the take-over is out: the switch
    // waits for it, and goes after it.
    hub.dispatch("snapShot.enable", json!({"on": false}));
    assert_eq!(page(&hub)["switchOn"], false);
    assert_eq!(sent(&hub, "plugins.saveSettings").len(), 1);
    hub.mc
        .answer(&hub.engine, "plugins.saveSettings", Ok(json!(null)));
    assert_eq!(page(&hub)["switchOn"], false);
    list(
        &hub,
        snapshot_entry("disabled", saves[0]["settings"].clone(), false),
    );
    assert_eq!(page(&hub)["switchOn"], false);
    let saves = sent(&hub, "plugins.saveSettings");
    assert_eq!(
        saves.last().unwrap(),
        &json!({"id": "snapshot", "settings": {"enabled": false}})
    );
    hub.mc
        .answer(&hub.engine, "plugins.enable", Ok(json!(null)));
    hub.mc
        .answer(&hub.engine, "plugins.saveSettings", Ok(json!(null)));
    list(
        &hub,
        snapshot_entry(
            "running",
            json!({"enabled": false, "shortcut": chord3()}),
            true,
        ),
    );
    assert_eq!(page(&hub)["switchOn"], false);
    assert!(desktop.borrow().bound.is_none());
}

#[test]
fn setup_waits_for_the_save_that_carries_its_shortcut() {
    let (hub, _) = rig("record-plugin-queued", portal("gnome"));
    list_snapshot(&hub, "running");
    // A shortcut saved from the page is out when setup saves another.
    hub.dispatch("snapShot.record.start", json!({}));
    hub.dispatch(
        "snapShot.record.key",
        json!({"key": 0x34, "modifiers": 0x0400_0000 | 0x0200_0000}),
    );
    hub.dispatch("snapShot.shortcut.save", json!({}));
    assert_eq!(sent(&hub, "plugins.saveSettings").len(), 1);
    hub.dispatch("snapShot.setup.open", json!({"step": "shortcut"}));
    hub.dispatch("snapShot.record.start", json!({}));
    hub.dispatch(
        "snapShot.record.key",
        json!({"key": 0x32, "modifiers": 0x0400_0000 | 0x0200_0000}),
    );
    hub.dispatch("snapShot.setup.done", json!({}));
    assert_eq!(page(&hub)["wizard"]["doneEnabled"], false);
    assert_eq!(sent(&hub, "plugins.saveSettings").len(), 1);
    // The earlier save is taken: setup's is still to go.
    let earlier = sent(&hub, "plugins.saveSettings")[0]["settings"]["shortcut"].clone();
    hub.mc
        .answer(&hub.engine, "plugins.saveSettings", Ok(json!(null)));
    assert!(!page(&hub)["wizard"].is_null());
    assert_eq!(page(&hub)["wizard"]["doneEnabled"], false);
    list(
        &hub,
        snapshot_entry(
            "running",
            json!({"enabled": true, "shortcut": earlier}),
            true,
        ),
    );
    let saves = sent(&hub, "plugins.saveSettings");
    assert_eq!(saves.len(), 2);
    assert_eq!(saves[1]["settings"]["shortcut"], chord());
    hub.mc.answer(
        &hub.engine,
        "plugins.saveSettings",
        Err(hal_c2_shell::mc::McError::new(
            "settings.json cannot be written",
        )),
    );
    // Refused: setup stays open, says so, and keeps its shortcut.
    let wizard = page(&hub)["wizard"].clone();
    assert_eq!(
        wizard["details"],
        "Couldn't save the shortcut. settings.json cannot be written"
    );
    assert_eq!(wizard["doneEnabled"], true);
    assert_eq!(page(&hub)["shortcut"]["keys"], "Ctrl+Shift+2");
}

#[test]
fn setup_finishes_once_the_mc_takes_the_shortcut() {
    let (hub, desktop) = rig("record-plugin", portal("gnome"));
    list_snapshot(&hub, "running");
    hub.dispatch("snapShot.enable", json!({"on": true}));
    hub.dispatch("snapShot.record.start", json!({}));
    // Ctrl+Shift+2, as Qt reports the press.
    hub.dispatch(
        "snapShot.record.key",
        json!({"key": 0x32, "modifiers": 0x0400_0000 | 0x0200_0000}),
    );
    hub.dispatch("snapShot.setup.done", json!({}));
    // Setup stays open, and cannot be finished twice, until the MC answers.
    assert!(!page(&hub)["wizard"].is_null());
    assert_eq!(page(&hub)["wizard"]["doneEnabled"], false);
    assert_eq!(sent(&hub, "plugins.saveSettings").len(), 1);
    hub.mc.answer(
        &hub.engine,
        "plugins.saveSettings",
        Err(hal_c2_shell::mc::McError::new(
            "settings.json cannot be written",
        )),
    );
    // Refused: setup says so and keeps the shortcut to save again.
    let wizard = page(&hub)["wizard"].clone();
    assert_eq!(
        wizard["details"],
        "Couldn't save the shortcut. settings.json cannot be written"
    );
    assert_eq!(wizard["doneEnabled"], true);
    assert_eq!(page(&hub)["shortcut"]["keys"], "Ctrl+Shift+2");
    hub.dispatch("snapShot.setup.done", json!({}));
    assert_eq!(sent(&hub, "plugins.saveSettings").len(), 2);
    list(
        &hub,
        snapshot_entry(
            "running",
            json!({"enabled": true, "shortcut": chord()}),
            true,
        ),
    );
    hub.mc
        .answer(&hub.engine, "plugins.saveSettings", Ok(json!(null)));
    assert!(page(&hub)["wizard"].is_null());
    assert_eq!(desktop.borrow().bound.as_deref(), Some("CTRL+SHIFT+2"));
}

#[test]
fn a_refused_save_shows_the_listing_again() {
    let (hub, desktop) = rig("pending-refused", portal("hyprland"));
    list_snapshot(&hub, "running");
    hub.dispatch("snapShot.enable", json!({"on": false}));
    assert!(desktop.borrow().bound.is_none());
    hub.mc.answer(
        &hub.engine,
        "plugins.saveSettings",
        Err(hal_c2_shell::mc::McError::new("no")),
    );
    assert_eq!(desktop.borrow().bound.as_deref(), Some("CTRL+SHIFT+3"));
}

#[test]
fn a_capture_joins_the_shown_thread_draft() {
    let (hub, desktop) = rig("capture", portal("hyprland"));
    set(&hub, "snapShotEnabled", json!(true));
    desktop.borrow_mut().on_capture = vec![window("  Terminal ", "make test ")];
    arrive(&hub, &desktop, vec![Event::Activated]);
    assert_eq!(desktop.borrow().played, ["soft-pop"]);
    let chips = chips(&hub);
    assert_eq!(chips.len(), 1);
    assert_eq!(chips[0]["name"], "window-2026-09-21T14-13-20.000Z.png");
    assert_eq!(chips[0]["source"]["appName"], "Terminal");
    assert_eq!(chips[0]["source"]["windowTitle"], "make test");
    assert!(toasts(&hub).is_empty());
}

#[test]
fn a_capture_from_the_picker_arrives_later() {
    let (hub, desktop) = rig("later", portal("hyprland"));
    set(&hub, "snapShotEnabled", json!(true));
    set(&hub, "snapShotPlaySound", json!(false));
    arrive(&hub, &desktop, vec![Event::Activated]);
    assert!(chips(&hub).is_empty());
    arrive(&hub, &desktop, vec![window("", "")]);
    let chips = chips(&hub);
    assert_eq!(chips.len(), 1);
    // The portal names neither app nor title.
    assert_eq!(chips[0]["source"]["appName"], "Window");
    assert!(desktop.borrow().played.is_empty());
}

#[test]
fn a_capture_goes_to_the_draft_the_window_shows() {
    let (hub, desktop) = rig("draft", portal("hyprland"));
    set(&hub, "snapShotEnabled", json!(true));
    hub.dispatch("thread.new", json!(null));
    assert_eq!(hub.published("route")["kind"], "draft");
    desktop.borrow_mut().on_capture = vec![window("Editor", "main.rs")];
    arrive(&hub, &desktop, vec![Event::Activated]);
    assert_eq!(hub.published("route")["kind"], "draft");
    assert_eq!(chips(&hub).len(), 1);
    assert!(toasts(&hub).is_empty());
}

#[test]
fn a_capture_whose_thread_is_gone_starts_a_draft() {
    let (hub, desktop) = rig("gone", portal("hyprland"));
    set(&hub, "snapShotEnabled", json!(true));
    // The thread the window showed is no longer in the cluster, and the
    // window is somewhere else.
    hub.dispatch("settings.open", json!({}));
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell",
            "mcs": [{"mc": "a", "online": true, "epoch": "e", "rev": 2,
                     "environment": {"environmentId": "env-1", "label": "env-1"}}],
            "rows": [project(json!({}))]}),
    );
    desktop.borrow_mut().on_capture = vec![window("Editor", "main.rs")];
    arrive(&hub, &desktop, vec![Event::Activated]);
    assert_eq!(hub.published("route")["kind"], "draft");
    assert_eq!(chips(&hub).len(), 1);
}

#[test]
fn a_capture_with_no_project_says_so() {
    let hub = clustered(launch_in("no-project"));
    hub.mc.set_ready(&hub.engine, true);
    shell(&hub, vec![]);
    let desktop = Rc::new(RefCell::new(Desktop {
        session: portal("hyprland"),
        ..Desktop::default()
    }));
    install(&hub, &desktop);
    set(&hub, "snapShotEnabled", json!(true));
    desktop.borrow_mut().on_capture = vec![window("Editor", "main.rs")];
    arrive(&hub, &desktop, vec![Event::Activated]);
    assert_eq!(
        toasts(&hub),
        [(
            "Snapshot taken, but no project is available".to_owned(),
            "Add a project, then capture the window again.".to_owned()
        )]
    );
}

#[test]
fn a_failed_capture_is_a_toast() {
    let (hub, desktop) = rig("failed", portal("hyprland"));
    set(&hub, "snapShotEnabled", json!(true));
    arrive(
        &hub,
        &desktop,
        vec![Event::Failed("The portal said no.".into())],
    );
    assert_eq!(
        toasts(&hub),
        [(
            "Snapshot failed".to_owned(),
            "The portal said no.".to_owned()
        )]
    );
}

#[test]
fn a_capture_too_big_to_attach_is_a_failure() {
    let (hub, desktop) = rig("too-big", portal("hyprland"));
    set(&hub, "snapShotEnabled", json!(true));
    hub.with_controller::<SnapShot, _>(|c, _| c.set_max_image_bytes(8));
    arrive(&hub, &desktop, vec![window("Editor", "main.rs")]);
    assert!(chips(&hub).is_empty());
    assert_eq!(
        toasts(&hub),
        [(
            "Snapshot failed".to_owned(),
            "The captured window is too large to attach.".to_owned()
        )]
    );
}

#[test]
fn the_backend_is_called_back_when_it_asked_and_not_when_it_cancelled() {
    let (hub, desktop) = rig("timers", portal("hyprland"));
    arrive(
        &hub,
        &desktop,
        vec![
            Event::After {
                token: 1,
                ms: 5_000,
            },
            Event::After {
                token: 2,
                ms: 8_000,
            },
            Event::Cancel(2),
        ],
    );
    hub.advance(4_999);
    assert!(desktop.borrow().timeouts.is_empty());
    hub.advance(1);
    assert_eq!(desktop.borrow().timeouts, [1]);
    hub.advance(10_000);
    assert_eq!(desktop.borrow().timeouts, [1]);
}
