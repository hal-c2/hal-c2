//! The Tools drawer against an MC with two devices, each with an appearance
//! of its own (ported from desktop-qt's `tst_DeviceToolsProp`, with its
//! regressions). The user opens and closes the drawer, moves between devices
//! and asks for a change; the MC holds its answers, so a read can land after
//! the drawer moved to the other device and a change can be refused. After
//! every step the drawer shows the current device's settings as the latest
//! landed answer left them, is busy exactly while a change is out, and keeps
//! the old value when refused.

use hal_c2_shell::device::tools::{Effect, Feed, Tools};
use proptest::prelude::*;
use serde_json::{Value as Json, json};
use std::collections::HashMap;

const DEVICES: [&str; 2] = ["phone", "tablet"];
const REFUSAL: &str = "Not allowed";

/// A call the MC holds: the read a drawer asked, or the change to `value`.
#[derive(Clone, Debug, PartialEq)]
struct Held {
    device: String,
    generation: u64,
    action: bool,
    value: String,
}

#[derive(Clone, Debug)]
enum Op {
    Target(usize),
    SetOpen(bool),
    Choose(bool),
    Refusing(bool),
    Answer,
    AnswerAll,
}

fn ops() -> impl Strategy<Value = Vec<Op>> {
    let op = prop_oneof![
        any::<usize>().prop_map(|d| Op::Target(d % 2)),
        any::<bool>().prop_map(Op::SetOpen),
        any::<bool>().prop_map(Op::Choose),
        any::<bool>().prop_map(Op::Choose),
        any::<bool>().prop_map(Op::Refusing),
        Just(Op::Answer),
        Just(Op::Answer),
        Just(Op::AnswerAll),
    ];
    prop::collection::vec(op, 1..40)
}

#[derive(Clone)]
struct Model {
    /// What each device reports, on the MC's side.
    mc: HashMap<String, String>,
    refusing: bool,
    target: String,
    open: bool,
    loaded: bool,
    pending: bool,
    shown: String,
    error: String,
    /// Retargeting starts a new generation: only its answers count.
    generation: u64,
    held: Vec<Held>,
}

impl Model {
    fn new() -> Self {
        Model {
            mc: HashMap::from([
                (DEVICES[0].into(), "light".into()),
                (DEVICES[1].into(), "dark".into()),
            ]),
            refusing: false,
            target: String::new(),
            open: false,
            loaded: false,
            pending: false,
            shown: String::new(),
            error: String::new(),
            generation: 0,
            held: Vec::new(),
        }
    }

    fn read(&mut self) {
        if !self.pending {
            self.error.clear();
        }
        self.held.push(Held {
            device: self.target.clone(),
            generation: self.generation,
            action: false,
            value: String::new(),
        });
    }

    fn answer_one(&mut self) {
        let call = self.held.remove(0);
        let current = call.generation == self.generation;
        if !call.action {
            if current {
                self.shown = self.mc[&call.device].clone();
                self.loaded = true;
            }
            return;
        }
        // An answer for a device the drawer has left ends nothing it shows.
        if current {
            self.pending = false;
        }
        if self.refusing {
            if current {
                self.error = REFUSAL.into();
            }
            return;
        }
        self.mc.insert(call.device.clone(), call.value.clone());
        if current {
            self.shown = call.value;
            self.loaded = true;
        }
    }
}

struct Sut {
    tools: Tools,
    settings: HashMap<String, String>,
    refusing: bool,
    held: Vec<(Json, u64, bool)>,
}

impl Sut {
    fn new() -> Self {
        Sut {
            tools: Tools::default(),
            settings: HashMap::from([
                (DEVICES[0].into(), "light".into()),
                (DEVICES[1].into(), "dark".into()),
            ]),
            refusing: false,
            held: Vec::new(),
        }
    }

    /// The calls the drawer asked for, held by the MC.
    fn collect(&mut self) {
        for effect in self.tools.take_effects() {
            if let Effect::Call {
                payload,
                generation,
                action,
                ..
            } = effect
            {
                self.held.push((payload, generation, action));
            }
        }
    }

    fn answer_one(&mut self) {
        let (payload, generation, action) = self.held.remove(0);
        let device = payload["deviceId"].as_str().unwrap_or_default().to_owned();
        if action {
            if self.refusing {
                self.tools.on_reply(generation, true, Err(REFUSAL.into()));
                return;
            }
            let value = payload["value"].as_str().unwrap_or_default().to_owned();
            self.settings.insert(device.clone(), value);
        }
        let detail = json!({
            "deviceId": device,
            "settings": {"appearance": self.settings[&device]},
            "foregroundApp": null,
        });
        self.tools.on_reply(generation, action, Ok(detail));
    }
}

fn check(model: &Model, sut: &Sut) -> Result<(), TestCaseError> {
    let view = sut.tools.view();
    prop_assert_eq!(view["open"].as_bool(), Some(model.open));
    prop_assert_eq!(view["loaded"].as_bool(), Some(model.loaded));
    prop_assert_eq!(view["pending"].as_bool(), Some(model.pending));
    prop_assert_eq!(view["error"].as_str(), Some(model.error.as_str()));
    prop_assert_eq!(sut.held.len(), model.held.len());
    if model.loaded {
        prop_assert_eq!(
            view["settings"]["appearance"].as_str(),
            Some(model.shown.as_str())
        );
    }
    Ok(())
}

proptest! {
    /// The tools show the current device's settings and stay busy while a
    /// change is out.
    #[test]
    fn the_tools_show_the_current_devices_settings_and_stay_busy_while_a_change_is_out(
        ops in ops()
    ) {
        let (mut model, mut sut) = (Model::new(), Sut::new());
        for op in ops {
            match op {
                Op::Target(d) => {
                    let device = DEVICES[d];
                    if device != model.target {
                        model.target = device.into();
                        model.generation += 1;
                        model.loaded = false;
                        model.pending = false;
                        model.error.clear();
                        model.shown.clear();
                        if model.open {
                            model.read();
                        }
                    }
                    sut.tools.set_target("env", "/hub", "local", device, "ios");
                }
                Op::SetOpen(open) => {
                    if open != model.open {
                        model.open = open;
                        if open && !model.target.is_empty() {
                            model.loaded = false;
                            model.read();
                        }
                    }
                    sut.tools.set_open(open);
                }
                Op::Choose(dark) => {
                    if model.target.is_empty() {
                        continue;
                    }
                    // A second change while one is out never reaches the device.
                    if !model.pending {
                        model.pending = true;
                        model.error.clear();
                        model.held.push(Held {
                            device: model.target.clone(),
                            generation: model.generation,
                            action: true,
                            value: if dark { "dark" } else { "light" }.into(),
                        });
                    }
                    sut.tools.choose("Appearance", if dark { "Dark" } else { "Light" });
                }
                Op::Refusing(refusing) => {
                    model.refusing = refusing;
                    sut.refusing = refusing;
                }
                Op::Answer => {
                    if model.held.is_empty() {
                        continue;
                    }
                    model.answer_one();
                    sut.answer_one();
                }
                Op::AnswerAll => {
                    if model.held.is_empty() {
                        continue;
                    }
                    while !model.held.is_empty() {
                        model.answer_one();
                    }
                    while !sut.held.is_empty() {
                        sut.answer_one();
                    }
                }
            }
            sut.collect();
            check(&model, &sut)?;
        }
    }
}

fn opened(device: &str) -> Tools {
    let mut tools = Tools::default();
    tools.set_target("env", "/hub", "local", device, "ios");
    tools.set_open(true);
    tools
}

fn calls(tools: &mut Tools) -> Vec<(u64, bool)> {
    tools
        .take_effects()
        .into_iter()
        .filter_map(|e| match e {
            Effect::Call {
                generation, action, ..
            } => Some((generation, action)),
            _ => None,
        })
        .collect()
}

/// The settings read on opening the drawer, answered while a change was out,
/// ended the change: the controls came back while it still ran.
#[test]
fn a_read_landing_during_a_change_keeps_the_drawer_busy() {
    let mut tools = Tools::default();
    tools.set_open(true);
    tools.set_target("env", "/hub", "local", "tablet", "ios");
    tools.choose("Appearance", "Dark");
    let held = calls(&mut tools);
    assert_eq!(held.len(), 2);
    assert!(!held[0].1, "the read goes first");
    tools.on_reply(
        held[0].0,
        false,
        Ok(json!({"deviceId": "tablet", "settings": {"appearance": "light"}, "foregroundApp": null})),
    );
    assert_eq!(tools.view()["loaded"], true);
    assert_eq!(tools.view()["pending"], true);
}

/// The app last in front on one device stayed offered on the next.
#[test]
fn relaunch_is_not_offered_after_moving_to_another_device() {
    let mut tools = opened("phone");
    let held = calls(&mut tools);
    tools.on_reply(
        held[0].0,
        false,
        Ok(json!({"deviceId": "phone", "settings": {}, "foregroundApp": {"id": "com.example.shop"}})),
    );
    assert_eq!(tools.view()["canRelaunch"], true);
    tools.set_target("env", "/hub", "local", "tablet", "ios");
    assert_eq!(tools.view()["canRelaunch"], false);
}

/// A failed read's message outlived the read after it.
#[test]
fn a_new_read_clears_a_failed_ones_message() {
    let mut tools = opened("phone");
    let held = calls(&mut tools);
    tools.on_reply(held[0].0, false, Err("The hub is gone".into()));
    assert_eq!(tools.view()["error"], "The hub is gone");
    tools.set_open(false);
    tools.set_open(true);
    assert_eq!(tools.view()["error"], "");
}

/// A foreground feed the hub kept ending was asked for again every 2s,
/// however long the hub stayed down.
#[test]
fn a_feed_that_keeps_ending_is_asked_for_less_often() {
    fn feed_token(tools: &mut Tools) -> u64 {
        tools
            .take_effects()
            .into_iter()
            .find_map(|e| match e {
                Effect::Follow {
                    feed: Feed::Foreground,
                    token,
                    ..
                } => Some(token),
                _ => None,
            })
            .expect("the foreground is followed")
    }
    fn retry(tools: &mut Tools) -> Option<i32> {
        tools.take_effects().into_iter().find_map(|e| match e {
            Effect::Retry(Some(wait)) => Some(wait),
            _ => None,
        })
    }
    let mut tools = opened("phone");
    let token = feed_token(&mut tools);
    // The hub serves no feed, so each ends as soon as it is asked for.
    tools.on_feed_end(Feed::Foreground, token);
    assert_eq!(retry(&mut tools), Some(2000));
    tools.retry_foreground();
    let token = feed_token(&mut tools);
    tools.on_feed_end(Feed::Foreground, token);
    assert_eq!(retry(&mut tools), Some(4000));

    // Opening the drawer again starts over.
    tools.set_open(false);
    tools.set_open(true);
    let token = feed_token(&mut tools);
    tools.on_feed_end(Feed::Foreground, token);
    assert_eq!(retry(&mut tools), Some(2000));
}
