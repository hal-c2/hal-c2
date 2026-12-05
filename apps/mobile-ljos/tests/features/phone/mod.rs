//! What only the phone has, over desktop-ljos's World: its root
//! (MobileShell, behind Main.qml's loader) in a phone's window, touches
//! on the item with an objectName, its pairing exchange and where it
//! keeps its session; and the phone's own steps, one file per domain as
//! mobile-qt's tests/features lays them out. A step the phone does
//! another way than the desktop registers with `Steps::surface_step`,
//! which wins over the shared definition.

mod composer;
mod composer_phone;
mod question;
mod pairing;
mod tablet;
mod terminal;
mod thread;

use std::path::PathBuf;
use std::sync::Arc;

use hal_c2_mobile::pairing::Exchange;
use ljos::item::{KeyEvent, PointerEvent, key};
use ljos::prelude::{Engine, ObjectId, Value};

use crate::harness::{Failure, Outcome, Steps};
use crate::world::World;
use crate::{expect, fail};

/// A phone's window until a step gives it another size.
pub const PHONE: (f64, f64) = (412.0, 915.0);

pub fn register(steps: &mut Steps) {
    pairing::register(steps);
    thread::register(steps);
    terminal::register(steps);
    tablet::register(steps);
    composer::register(steps);
    composer_phone::register(steps);
    question::register(steps);
}

/// The phone's own state in a scenario (a World part).
#[derive(Default)]
pub struct Phone {
    /// The exchange pairing spends links with, in place of
    /// `hal_c2_mc::pairing`'s network one; [`default_exchange`] until a
    /// step sets another.
    pub exchange: Option<Exchange>,
    /// Where pairing.json goes instead of the home's data (a device with
    /// no room to save a session).
    pub pairing_path: Option<PathBuf>,
    /// A setting above changed since the shell started: opening the app
    /// starts it again with it, as the app reads them at its start.
    pub changed: bool,
    /// The link the scenario is about.
    pub link: String,
    /// The thread the scenario is about, by id.
    pub thread: String,
    /// The window's size when a step chose one; it outlasts a restart.
    pub size: Option<(f64, f64)>,
    /// The app was built without the terminal.
    pub no_terminal: bool,
    /// The environment has nothing yet: pairing seeds no project.
    pub empty: bool,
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
    fn back(&mut self) -> Outcome;
    fn item(&self, object_name: &str) -> Outcome<ObjectId>;
    fn read(&self, item: ObjectId, name: &str) -> Value;
    fn text_of(&self, item: ObjectId, name: &str) -> String;
    fn flag(&self, item: ObjectId, name: &str) -> bool;
    fn touch(&mut self, object_name: &str) -> Outcome;
    fn touch_item(&mut self, item: ObjectId) -> Outcome;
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

fn root(engine: &Engine) -> Option<ObjectId> {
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
        if self.phone().changed {
            self.phone().changed = false;
            self.restart()?;
        }
        let engine = self.engine().clone();
        // Main.qml's loader, showing the phone's shell, from the pack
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

    fn set_exchange(&mut self, exchange: Exchange) {
        let phone = self.phone();
        phone.exchange = Some(exchange);
        phone.changed = true;
    }

    /// The device has no room to save a session: pairing.json would go
    /// under a file, so writing it fails and the old one stays.
    fn fill_storage(&mut self) {
        let blocker = self.home_dir().join("full");
        std::fs::write(&blocker, "full").expect("a file in the way");
        let phone = self.phone();
        phone.pairing_path = Some(blocker.join("pairing.json"));
        phone.changed = true;
    }

    /// Where the phone keeps its pairing (`<home>/data/pairing.json`, or
    /// what a step put in its place).
    fn pairing_file(&self) -> PathBuf {
        self.peek_part::<Phone>()
            .and_then(|p| p.pairing_path.clone())
            .unwrap_or_else(|| self.home_dir().join("data/pairing.json"))
    }

    /// A `hal-c2:` link the system opens the app with.
    fn follow_link(&mut self, link: &str) -> Outcome {
        let engine = self.engine().clone();
        hal_c2_mobile::pairing::offer_link(&engine, link);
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

    /// The first item under `from` (itself included) that `matches`.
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
            if depth > 64 {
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

    /// The system's Back: Android's back gesture, the key MobileShell's
    /// Shortcut takes.
    fn back(&mut self) -> Outcome {
        self.key(&KeyEvent::press(key::BACK))?;
        self.key(&KeyEvent::release(key::BACK))?;
        Ok(())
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
    /// Ljós both; naming them a finger's (`PointerSource::FINGER`) is not
    /// in the Ljós facade yet (hal-c2/ljos-ui#623).
    fn touch(&mut self, object_name: &str) -> Outcome {
        let item = PhoneWorld::item(self, object_name)?;
        self.touch_item(item)
    }

    /// A finger on `item`, at its centre.
    fn touch_item(&mut self, item: ObjectId) -> Outcome {
        let object_name = name_of(self.engine(), item);
        let (visible, enabled) = (
            PhoneWorld::flag(self, item, "visible"),
            PhoneWorld::flag(self, item, "enabled"),
        );
        expect!(
            visible && enabled,
            "{object_name} cannot be touched (visible {visible}, enabled {enabled})"
        );
        let engine = self.engine().clone();
        let (width, height) = (
            engine.read_by_name(item, "width").to_number(),
            engine.read_by_name(item, "height").to_number(),
        );
        let (x, y) = match engine.invoke_by_name(
            item,
            "mapToItem",
            &[
                Value::Null,
                Value::from(width / 2.0),
                Value::from(height / 2.0),
            ],
        ) {
            Ok(Value::Point(point)) => (point.x, point.y),
            other => fail!("no point for {object_name}: {other:?}"),
        };
        self.pointer(|now| PointerEvent::press(x, y, now))?;
        self.pointer(|now| PointerEvent::release(x, y, now))?;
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
