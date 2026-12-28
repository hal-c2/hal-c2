//! What only the phone has, over desktop's World: its root
//! (MobileShell, behind Main.ljos's loader) in a phone's window, touches
//! on the item with an objectName, its pairing exchange and where it
//! keeps its session; and the phone's own steps, one file per domain as
//! mobile-qt's tests/features lays them out. A step the phone does
//! another way than the desktop registers with `Steps::surface_step`,
//! which wins over the shared definition.

mod agents;
mod approvals;
mod composer;
mod composer_drafts;
mod composer_editing;
mod composer_menus;
mod composer_models;
mod composer_permissions;
mod composer_phone;
mod connection;
mod files;
mod flows;
mod gestures;
mod git;
mod home;
pub mod maintenance;
mod new_task;
pub mod notifications;
mod offline;
pub mod pairing;
mod pending_thread;
mod project;
mod project_settings;
mod pull_requests;
mod question;
mod review;
pub mod scan;
mod scrolling;
mod source_control;
pub mod space;
mod streaming;
mod tablet;
mod terminal;
pub mod thread;
mod thread_archive;
mod thread_list_rows;
mod thread_menu_list;
mod thread_menu_touch;
mod thread_pin;
mod thread_snooze;
mod thread_status;
mod thread_titles;
mod timeline;
mod usage;
mod worktree;

use std::path::PathBuf;
use std::sync::Arc;

use hal_c2_mobile::pairing::Exchange;
use ljos::item::{PointerEvent, PointerId, PointerSource};
use ljos::prelude::{Engine, ObjectId, Value};

use crate::harness::{Failure, Outcome, Steps};
use crate::world::World;
use crate::{expect, fail};

/// A phone's window until a step gives it another size.
pub const PHONE: (f64, f64) = (412.0, 915.0);

pub fn register(steps: &mut Steps) {
    agents::register(steps);
    approvals::register(steps);
    files::register(steps);
    flows::register(steps);
    gestures::register(steps);
    git::register(steps);
    pairing::register(steps);
    notifications::register(steps);
    home::register(steps);
    connection::register(steps);
    offline::register(steps);
    thread::register(steps);
    streaming::register(steps);
    scan::register(steps);
    maintenance::register(steps);
    project::register(steps);
    project_settings::register(steps);
    pull_requests::register(steps);
    review::register(steps);
    scrolling::register(steps);
    space::register(steps);
    timeline::register(steps);
    worktree::register(steps);
    terminal::register(steps);
    tablet::register(steps);
    composer::register(steps);
    composer_permissions::register(steps);
    composer_phone::register(steps);
    composer_drafts::register(steps);
    composer_editing::register(steps);
    composer_menus::register(steps);
    new_task::register(steps);
    composer_models::register(steps);
    question::register(steps);
    usage::register(steps);
    source_control::register(steps);
    thread_archive::register(steps);
    thread_list_rows::register(steps);
    thread_menu_list::register(steps);
    thread_pin::register(steps);
    thread_snooze::register(steps);
    pending_thread::register(steps);
    thread_status::register(steps);
    thread_titles::register(steps);
}

/// The scenario a World runs (a World part main.rs sets): a step two
/// features word alike, one on the phone's screens and one on a brick
/// they share, takes its way from the feature.
#[derive(Default)]
pub struct Scenario {
    /// Its file, relative to features/.
    pub file: String,
}

/// The phone's own state in a scenario (a World part).
#[derive(Default)]
pub struct Phone {
    /// The exchange pairing spends links with, in place of
    /// `hal_c2_mc::pairing`'s network one; [`default_exchange`] until a
    /// step sets another.
    pub exchange: Option<Exchange>,
    /// A setting above changed since the shell started: opening the app
    /// starts it again with it, as the app reads them at its start.
    pub changed: bool,
    /// The link the scenario is about.
    pub link: String,
    /// The thread the scenario is about, by id.
    pub thread: String,
    /// How long the phone's connection checks wait, as it set it at start.
    pub probe_timeout: Option<std::time::Duration>,
    /// The window's size when a step chose one; it outlasts a restart.
    pub size: Option<(f64, f64)>,
    /// The app was built without the terminal.
    pub no_terminal: bool,
    /// The environment has nothing yet: pairing seeds no project.
    pub empty: bool,
}

/// The data folder a scenario closed to writing, opened again with the
/// scenario (a World part, dropped before its home is removed).
#[derive(Default)]
struct Full(Option<PathBuf>);

impl Drop for Full {
    fn drop(&mut self) {
        if let Some(data) = &self.0 {
            set_mode(data, 0o700);
        }
    }
}

fn set_mode(path: &std::path::Path, mode: u32) {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode))
        .expect("the phone's data could not be closed to writing");
}

/// The window at `width` by `height`, now and whenever the app starts
/// again.
pub fn set_size(world: &mut World, width: f64, height: f64) -> Outcome {
    world.phone().size = Some((width, height));
    if world.running() {
        world.resize(width, height)?;
    }
    Ok(())
}

/// The root the phone shows in this engine, once the app is open.
#[derive(Default)]
struct Root(std::cell::Cell<Option<ObjectId>>);

/// An MC that sells a session for every link, until a step says
/// otherwise: mobile-qt's PairableMc stand-in.
pub fn default_exchange() -> Exchange {
    fake_exchange(hal_c2_mc::pairing::Outcome::Paired, None)
}

/// The phone's side of a World.
pub trait PhoneWorld {
    fn phone(&mut self) -> &mut Phone;
    fn is_open(&self) -> bool;
    fn open(&mut self) -> Outcome;
    fn close(&mut self) -> Outcome;
    fn set_exchange(&mut self, exchange: Exchange);
    fn fill_storage(&mut self);
    fn pairing_file(&self) -> PathBuf;
    fn follow_link(&mut self, link: &str) -> Outcome;
    fn find(&self, object_name: &str) -> Option<ObjectId>;
    fn find_where(&self, matches: impl Fn(&Engine, ObjectId) -> bool) -> Option<ObjectId>;
    fn find_under(
        &self,
        from: ObjectId,
        matches: impl Fn(&Engine, ObjectId) -> bool,
    ) -> Option<ObjectId>;
    fn texts(&self) -> Vec<String>;
    fn back(&mut self) -> Outcome<bool>;
    fn item(&self, object_name: &str) -> Outcome<ObjectId>;
    fn read(&self, item: ObjectId, name: &str) -> Value;
    fn text_of(&self, item: ObjectId, name: &str) -> String;
    fn flag(&self, item: ObjectId, name: &str) -> bool;
    fn touch(&mut self, object_name: &str) -> Outcome;
    fn touch_item(&mut self, item: ObjectId) -> Outcome;
    fn let_popups_settle(&mut self) -> Outcome;
    fn hold(&mut self, item: ObjectId, until: impl Fn(&World) -> bool, what: &str) -> Outcome;
    fn wait_until(
        &mut self,
        condition: impl FnMut(&World) -> bool,
        what: impl Fn(&World) -> String,
    ) -> Outcome;
}

fn name_of(engine: &Engine, item: ObjectId) -> String {
    engine
        .to_js_string(&engine.read_by_name(item, "objectName"))
        .to_string()
}

pub(crate) fn root(engine: &Engine) -> Option<ObjectId> {
    engine.extension::<Root>().0.get()
}

impl PhoneWorld for World {
    fn phone(&mut self) -> &mut Phone {
        self.part::<Phone>()
    }

    /// The app is open: the phone's root is in the window.
    fn is_open(&self) -> bool {
        self.running() && root(self.engine()).is_some()
    }

    /// The user opens the app: its root, as main.rs shows it, in the
    /// window; a phone whose pairing settings changed since the shell
    /// started starts again with them.
    fn open(&mut self) -> Outcome {
        if self.is_open() && !self.phone().changed {
            return self.pump();
        }
        if !self.running() {
            self.phone().changed = false;
            self.launch();
        } else if self.phone().changed {
            self.phone().changed = false;
            self.restart()?;
        }
        let engine = self.engine().clone();
        // Main.ljos's loader, showing the phone's shell, from the pack
        // build.rs made, as main.rs gives the app its source.
        engine.set_component_source(hal_c2_mobile::pack());
        crate::world::install_text_compiler(&engine);
        let item = hal_c2_shell::runtime::open(&engine).map_err(Failure)?;
        engine.extension::<Root>().0.set(Some(item));
        self.with_window(|_, window| window.show(item))?
            .map_err(|e| Failure(e.to_string()))?;
        if let Some((width, height)) = self.phone().size {
            self.resize(width, height)?;
        }
        self.pump()
    }

    /// The user closes the app: its process goes, and with it its
    /// connection; what it keeps on disk stays.
    fn close(&mut self) -> Outcome {
        self.quit()?;
        // The process that knew it was in front is gone.
        hal_c2_mobile::push_inbox::set_foreground(false);
        Ok(())
    }

    fn set_exchange(&mut self, exchange: Exchange) {
        let phone = self.phone();
        phone.exchange = Some(exchange);
        phone.changed = true;
    }

    /// The device has no room to save a session: the folder pairing.json
    /// is written in takes nothing more, so writing it fails and the old
    /// one stays, as mobile-qt's World closes its data.
    fn fill_storage(&mut self) {
        let data = self.home_dir().join("data");
        std::fs::create_dir_all(&data).expect("the phone's data");
        set_mode(&data, 0o500);
        self.part::<Full>().0 = Some(data);
    }

    /// Where the phone keeps its pairing.
    fn pairing_file(&self) -> PathBuf {
        self.home_dir().join("data/pairing.json")
    }

    /// A `hal-c2:` link the system opens the app with, opening it first
    /// when it is not running: a thread link shows that thread, others go
    /// to pairing (main.rs's `notifications::open_link`).
    fn follow_link(&mut self, link: &str) -> Outcome {
        if !self.is_open() {
            self.open()?;
        }
        let engine = self.engine().clone();
        hal_c2_mobile::notifications::open_link(&engine, link);
        self.pump()
    }

    /// The item named `object_name` under the phone's root, however deep
    /// a Loader put it.
    fn find(&self, object_name: &str) -> Option<ObjectId> {
        PhoneWorld::find_where(self, |engine, item| name_of(engine, item) == object_name)
    }

    /// The first item under the phone's root that `matches`, depth first.
    fn find_where(&self, matches: impl Fn(&Engine, ObjectId) -> bool) -> Option<ObjectId> {
        if !self.running() {
            return None;
        }
        PhoneWorld::find_under(self, root(self.engine())?, matches)
    }

    /// The first item on screen under `from` (itself included) that
    /// `matches`.
    fn find_under(
        &self,
        from: ObjectId,
        matches: impl Fn(&Engine, ObjectId) -> bool,
    ) -> Option<ObjectId> {
        let engine = self.engine();
        fn walk(
            engine: &Engine,
            item: ObjectId,
            matches: &dyn Fn(&Engine, ObjectId) -> bool,
            depth: usize,
        ) -> Option<ObjectId> {
            // What is hidden is not on screen, nor anything under it.
            if depth > 64 || matches!(engine.read_by_name(item, "visible"), Value::Bool(false)) {
                return None;
            }
            if matches(engine, item) {
                return Some(item);
            }
            engine
                .children(item)
                .into_iter()
                .find_map(|child| walk(engine, child, matches, depth + 1))
        }
        walk(engine, from, &matches, 0)
    }

    /// Every visible item's `text`, in the order the tree holds them: what
    /// the screen says, for a failure to show.
    fn texts(&self) -> Vec<String> {
        let mut found = Vec::new();
        if !self.running() {
            return found;
        }
        let engine = self.engine();
        fn collect(engine: &Engine, item: ObjectId, found: &mut Vec<String>, depth: usize) {
            if depth > 64 || matches!(engine.read_by_name(item, "visible"), Value::Bool(false)) {
                return;
            }
            let text = engine.read_by_name(item, "text");
            if !matches!(text, Value::Undefined | Value::Null) {
                let text = engine.to_js_string(&text).to_string();
                if !text.is_empty() {
                    found.push(text);
                }
            }
            for child in engine.children(item) {
                collect(engine, child, found, depth + 1);
            }
        }
        if let Some(item) = root(engine) {
            collect(engine, item, &mut found, 0);
        }
        found
    }

    /// The system's Back as Android delivers it, a gesture, a button or a key
    /// alike: to the app's `Back` handlers and never as a key
    /// (`LjosActivity.java`, `ljos_shell::android`). Whether one took it; when
    /// none does, the app goes to the background.
    fn back(&mut self) -> Outcome<bool> {
        let taken = ljos_quick::deliver_back(self.engine(), ljos_quick::BackStep::Invoked, 0.0);
        self.advance(0)?;
        Ok(taken)
    }

    fn item(&self, object_name: &str) -> Outcome<ObjectId> {
        PhoneWorld::find(self, object_name)
            .ok_or_else(|| Failure(format!("no item named {object_name}")))
    }

    fn read(&self, item: ObjectId, name: &str) -> Value {
        self.engine().read_by_name(item, name)
    }

    fn text_of(&self, item: ObjectId, name: &str) -> String {
        self.engine()
            .to_js_string(&PhoneWorld::read(self, item, name))
            .to_string()
    }

    fn flag(&self, item: ObjectId, name: &str) -> bool {
        matches!(PhoneWorld::read(self, item, name), Value::Bool(true))
    }

    /// A finger on the item named `object_name`, at its centre: a press
    /// and release through the window, as a tap reaches it. The events are
    /// the mouse's, which one finger is to what is under it in Qt and in
    /// Ljós both. A hold is a finger's: a long press is a touch screen's.
    fn touch(&mut self, object_name: &str) -> Outcome {
        let item = PhoneWorld::item(self, object_name)?;
        self.touch_item(item)
    }

    /// A finger on `item`, at its centre, once no sheet is on its way.
    fn touch_item(&mut self, item: ObjectId) -> Outcome {
        self.let_popups_settle()?;
        let (x, y) = centre(self, item)?;
        self.pointer(|now| PointerEvent::press(x, y, now))?;
        self.pointer(|now| PointerEvent::release(x, y, now))?;
        Ok(())
    }

    /// Time passes until no modal popup is on its way in or out, as it does
    /// before a person's next tap. A sheet that fades out keeps every touch
    /// from what is behind it until it is gone, and the window's clock
    /// stands still between a step's touches, so without this the next one
    /// falls in the instant the fade starts and reaches nothing.
    fn let_popups_settle(&mut self) -> Outcome {
        // Under hidden items too: a sheet still fades over the window once
        // the screen it was made in has gone (home's More, into Settings).
        fn on_its_way(engine: &Engine, item: ObjectId, depth: usize) -> Option<ObjectId> {
            let read = |name: &str| engine.read_by_name(item, name);
            let on = |name: &str| matches!(read(name), Value::Bool(true));
            if on("modal") && on("visible") && matches!(read("opened"), Value::Bool(false)) {
                return Some(item);
            }
            if depth > 64 {
                return None;
            }
            engine
                .children(item)
                .into_iter()
                .find_map(|child| on_its_way(engine, child, depth + 1))
        }
        let blocking = |world: &World| {
            let engine = world.engine();
            on_its_way(engine, root(engine)?, 0)
        };
        let mut passed = 0;
        while let Some(popup) = blocking(self) {
            expect!(
                passed < 1000,
                "the modal popup \"{}\" is still on its way in or out after {passed} ms, \
                 and keeps every touch from what is behind it",
                name_of(self.engine(), popup)
            );
            self.advance(50)?;
            self.pump()?;
            passed += 50;
        }
        Ok(())
    }

    /// A finger held on `item` until `until` holds (a long press's menu),
    /// then lifted.
    fn hold(&mut self, item: ObjectId, until: impl Fn(&World) -> bool, what: &str) -> Outcome {
        self.let_popups_settle()?;
        let (x, y) = centre(self, item)?;
        let finger = |event: PointerEvent| {
            event
                .with_source(PointerSource::FINGER)
                .with_id(PointerId(1))
        };
        self.pointer(|now| finger(PointerEvent::press(x, y, now)))?;
        let mut held = 0;
        while !until(self) && held < 3000 {
            self.advance(100)?;
            held += 100;
        }
        self.pointer(|now| finger(PointerEvent::release(x, y, now)))?;
        expect!(until(self), "{what} after holding for {held} ms");
        Ok(())
    }

    /// Waits as the World does, for what `what` names.
    fn wait_until(
        &mut self,
        condition: impl FnMut(&World) -> bool,
        what: impl Fn(&World) -> String,
    ) -> Outcome {
        self.wait_for_with(condition, what)
    }
}

/// The centre of `item` in the window, if a finger can reach it.
fn centre(world: &World, item: ObjectId) -> Outcome<(f64, f64)> {
    let engine = world.engine();
    let object_name = name_of(engine, item);
    let (visible, enabled) = (
        PhoneWorld::flag(world, item, "visible"),
        PhoneWorld::flag(world, item, "enabled"),
    );
    expect!(
        visible && enabled,
        "{object_name} cannot be touched (visible {visible}, enabled {enabled})"
    );
    let (width, height) = (
        engine.read_by_name(item, "width").to_number(),
        engine.read_by_name(item, "height").to_number(),
    );
    match engine.invoke_by_name(
        item,
        "mapToItem",
        &[
            Value::Null,
            Value::from(width / 2.0),
            Value::from(height / 2.0),
        ],
    ) {
        Ok(Value::Point(point)) => Ok((point.x, point.y)),
        other => fail!("no point for {object_name}: {other:?}"),
    }
}

/// A pairing exchange that never reaches the network: `outcome` for every
/// link, with `next` as what a paid one bought.
pub fn fake_exchange(
    outcome: hal_c2_mc::pairing::Outcome,
    next: Option<(String, String, String)>,
) -> Exchange {
    Arc::new(move |link, _client| {
        let (label, environment_id, token) = next
            .clone()
            .unwrap_or_else(|| ("My MacBook".into(), "env-phone".into(), "session-1".into()));
        let mut descriptor = serde_json::Map::new();
        descriptor.insert("environmentId".into(), environment_id.into());
        descriptor.insert("label".into(), label.into());
        descriptor.insert(
            "orchestrationProtocolVersion".into(),
            hal_c2_mc::PROTOCOL.into(),
        );
        hal_c2_mc::pairing::Pairing {
            outcome,
            origin: link.origins.first().cloned().unwrap_or_default(),
            token: if outcome == hal_c2_mc::pairing::Outcome::Paired {
                token
            } else {
                String::new()
            },
            descriptor,
            expires_at: None,
        }
    })
}
