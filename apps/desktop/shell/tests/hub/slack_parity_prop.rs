//! Settings → Integrations → Slack against a fake MC whose HalC2.Slack takes
//! good tokens, refuses a bad bot token, forgets the tokens on disconnect and
//! hands out its app manifest (port of mobile-qt's tst_SlackSettingsProp).
//!
//! The user opens and leaves the page, connects (good, refused or blank
//! tokens), disconnects and copies the manifest; the MC drops and regains
//! Slack on its own, another client connects or disconnects it, and the MC
//! holds its answers to give them one by one or all at once, so a reply can
//! land after the page was left and come back to, even while another call is
//! out. The MC may also do a call and push its status but answer later, after
//! other pushes. A status the MC pushes is newer than the page's own error
//! and than an answer that arrives after it. The MC may turn the slack shape
//! down and take it again: a page that opens meanwhile says why until the
//! user retries. After every step the published section, the clipboard and
//! the toasts are what the model says, and no token is ever published.

use std::cell::RefCell;
use std::collections::{HashSet, VecDeque};
use std::rc::Rc;

use hal_c2_shell::bridge::Bridge;
use proptest::prelude::*;
use serde_json::{Value, json};

use crate::Hub;
use crate::page::{failure, hub_with, open};

const BOT: &str = "xoxb-prop-bot";
const APP: &str = "xapp-prop-app";
const REFUSED_BOT: &str = "xoxb-refused";
const REFUSAL: &str = "Slack refused the bot token: invalid_auth";
const BLANK: &str = "Enter both the bot token and the app token.";
const MANIFEST: &str = "socket_mode_enabled: true\n";
const COPIED: &str = "Slack app manifest copied";
const UNREACHABLE: &str = "MC unavailable: noconnection";
const INTEGRATIONS: &str = "/settings/integrations";
const GENERAL: &str = "/settings/general";

/// HalC2.Slack's status, as the MC holds it.
#[derive(Clone, Debug, PartialEq)]
struct Status {
    state: &'static str,
    tokens_set: bool,
    error: &'static str,
}

const OFF: Status = Status {
    state: "off",
    tokens_set: false,
    error: "",
};
const CONNECTED: Status = Status {
    state: "connected",
    tokens_set: true,
    error: "",
};
const FAILED: Status = Status {
    state: "failed",
    tokens_set: false,
    error: REFUSAL,
};

fn status_json(status: &Status) -> Value {
    let up = status.state == "connected";
    json!({
        "state": status.state,
        "team": if up { json!("acme") } else { Value::Null },
        "teamId": if up { json!("T0ACME") } else { Value::Null },
        "bot": if up { json!("HAL") } else { Value::Null },
        "botUserId": if up { json!("UHAL") } else { Value::Null },
        "error": if status.error.is_empty() { Value::Null } else { json!(status.error) },
        "tokensSet": status.tokens_set,
    })
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Op {
    Good,
    Refused,
    Disconnect,
    Manifest,
}

/// A call the MC holds, the page visit it was made in, and how many statuses
/// the page had taken when it was made.
#[derive(Clone, Debug)]
struct Held {
    op: Op,
    visit: u32,
    statuses: u32,
    said: Status,
}

#[derive(Clone, Debug)]
struct Model {
    mc: Status,
    unreachable: bool,
    open: bool,
    failed: bool,
    visit: u32,
    pending: &'static str,
    error: &'static str,
    statuses: u32,
    holding: bool,
    held: VecDeque<Held>,
    late: VecDeque<Held>,
    clipboard: String,
    copied: usize,
}

impl Model {
    fn new() -> Model {
        Model {
            mc: OFF,
            unreachable: false,
            open: false,
            failed: false,
            visit: 0,
            pending: "",
            error: "",
            statuses: 0,
            holding: false,
            held: VecDeque::new(),
            late: VecDeque::new(),
            clipboard: String::new(),
            copied: 0,
        }
    }

    /// The MC does what it was asked; the page hears the answer, then the
    /// status a connect or disconnect pushes.
    fn perform(&mut self, call: &Held) {
        self.act(call);
        self.answer(call);
        if call.op != Op::Manifest {
            self.pushed();
        }
    }

    fn act(&mut self, call: &Held) {
        match call.op {
            Op::Good => self.mc = CONNECTED,
            Op::Refused => self.mc = FAILED,
            Op::Disconnect => self.mc = OFF,
            Op::Manifest => {}
        }
    }

    /// An answer counts on the visit it was asked in; what it says about
    /// Slack counts only if no status came since it was asked.
    fn answer(&mut self, call: &Held) {
        if call.visit != self.visit {
            return;
        }
        self.pending = "";
        if call.op == Op::Manifest {
            self.clipboard = MANIFEST.to_owned();
            self.copied += 1;
        } else if call.statuses == self.statuses {
            if call.op == Op::Refused {
                self.error = REFUSAL;
            } else {
                self.statuses += 1;
            }
        }
    }

    /// The MC pushed its status: an open page takes it in place of its own
    /// error.
    fn pushed(&mut self) {
        if !self.open || self.failed {
            return;
        }
        self.error = "";
        self.statuses += 1;
    }

    /// The page follows Slack afresh: answers asked before are dropped.
    fn follow(&mut self) {
        self.visit += 1;
        self.pending = "";
        self.error = "";
        self.failed = self.open && self.unreachable;
    }

    fn ask(&mut self, op: Op, name: &'static str) {
        self.pending = name;
        if op != Op::Manifest {
            self.error = "";
        }
        let call = Held {
            op,
            visit: self.visit,
            statuses: self.statuses,
            said: OFF,
        };
        if self.holding {
            self.held.push_back(call);
        } else {
            self.perform(&call);
        }
    }

    fn acts(&self) -> bool {
        self.open && !self.failed && self.pending.is_empty()
    }

    fn expected(&self) -> Value {
        if !self.open {
            return json!({"open": false});
        }
        if self.failed {
            return json!({
                "open": true, "loaded": false, "failed": true, "editable": false,
                "statusNote": "", "state": "off", "team": "", "bot": "",
                "error": UNREACHABLE, "tokensSet": false, "pending": "",
            });
        }
        let up = self.mc.state == "connected";
        json!({
            "open": true, "loaded": true, "failed": false, "editable": true,
            "statusNote": "", "state": self.mc.state,
            "team": if up { "acme" } else { "" },
            "bot": if up { "HAL" } else { "" },
            "error": if self.error.is_empty() { self.mc.error } else { self.error },
            "tokensSet": self.mc.tokens_set, "pending": self.pending,
        })
    }
}

/// The MC's Slack, held answers and all.
struct World {
    hub: Hub,
    slack: Status,
    unreachable: bool,
    holding: bool,
    /// Calls seen so far, and the ones held, in order.
    seen: usize,
    held: VecDeque<usize>,
    /// Calls done and pushed, whose answer is still to come.
    late: VecDeque<(usize, Result<Value, &'static str>)>,
    greeted: HashSet<u64>,
    copied: Rc<RefCell<Vec<String>>>,
}

impl World {
    fn new() -> World {
        let hub = hub_with(json!({"settings": {}}));
        let copied = Rc::new(RefCell::new(Vec::new()));
        let sink = copied.clone();
        Bridge::of(&hub.engine).set_clipboard_writer(&hub.engine, move |text| {
            sink.borrow_mut().push(text.to_owned());
            true
        });
        World {
            hub,
            slack: OFF,
            unreachable: false,
            holding: false,
            seen: 0,
            held: VecDeque::new(),
            late: VecDeque::new(),
            greeted: HashSet::new(),
            copied,
        }
    }

    fn broadcast(&self) {
        self.hub.mc.frame(
            &self.hub.engine,
            "slack",
            "",
            json!({"t": "slack", "status": status_json(&self.slack)}),
        );
    }

    fn op_of(&self, index: usize) -> Op {
        let calls = self.hub.mc.calls.borrow();
        let (_, method, payload) = &calls[index];
        match method.as_str() {
            "slack.manifest" => Op::Manifest,
            "slack.disconnect" => Op::Disconnect,
            "slack.connect" if payload["botToken"] == REFUSED_BOT => Op::Refused,
            "slack.connect" => Op::Good,
            other => panic!("unexpected call {other}"),
        }
    }

    /// What the MC does for a call: its status changes, and the answer it
    /// would give.
    fn act(&mut self, op: Op) -> Result<Value, &'static str> {
        match op {
            Op::Manifest => Ok(json!({"manifest": MANIFEST})),
            Op::Good => {
                self.slack = CONNECTED;
                Ok(status_json(&self.slack))
            }
            Op::Refused => {
                self.slack = FAILED;
                Err(REFUSAL)
            }
            Op::Disconnect => {
                self.slack = OFF;
                Ok(status_json(&self.slack))
            }
        }
    }

    fn reply(&self, index: usize, result: Result<Value, &'static str>) {
        self.hub
            .mc
            .reply(&self.hub.engine, index, result.map_err(failure));
    }

    fn perform(&mut self, index: usize) {
        let op = self.op_of(index);
        let result = self.act(op);
        self.reply(index, result);
        if op != Op::Manifest {
            self.broadcast();
        }
    }

    /// The MC greets each new subscription with its status, or turns the
    /// shape down; calls made meanwhile are held or done.
    fn pump(&mut self) {
        loop {
            let mut moved = false;
            for (id, shape) in self.hub.mc.subscriptions() {
                if shape["type"] != "slack" || !self.greeted.insert(id.0) {
                    continue;
                }
                moved = true;
                let frame = if self.unreachable {
                    json!({"t": "error", "reason": UNREACHABLE})
                } else {
                    json!({"t": "slack", "status": status_json(&self.slack)})
                };
                self.hub.mc.frame_to(&self.hub.engine, id, frame);
            }
            let total = self.hub.mc.calls.borrow().len();
            while self.seen < total {
                let index = self.seen;
                self.seen += 1;
                let slack = self.hub.mc.calls.borrow()[index].1.starts_with("slack.");
                if !slack {
                    continue;
                }
                moved = true;
                if self.holding {
                    self.held.push_back(index);
                } else {
                    self.perform(index);
                }
            }
            if !moved {
                break;
            }
        }
    }

    fn section(&self) -> Value {
        self.hub.published("slackSettings")
    }

    fn copied_toasts(&self) -> usize {
        self.hub.published("toasts")["items"]
            .as_array()
            .map(|items| items.iter().filter(|i| i["title"] == COPIED).count())
            .unwrap_or(0)
    }
}

#[derive(Clone, Debug)]
enum Step {
    Open(bool),
    Connect(u8),
    Disconnect,
    CopyManifest,
    Drop,
    Elsewhere(bool),
    Hold,
    AnswerOne,
    PushFirst,
    AnswerLate,
    Release,
    Unreachable,
    Retry,
}

fn step() -> impl Strategy<Value = Step> {
    prop_oneof![
        3 => any::<bool>().prop_map(Step::Open),
        2 => (0u8..3).prop_map(Step::Connect),
        1 => Just(Step::Disconnect),
        1 => Just(Step::CopyManifest),
        1 => Just(Step::Drop),
        1 => any::<bool>().prop_map(Step::Elsewhere),
        2 => Just(Step::Hold),
        2 => Just(Step::AnswerOne),
        2 => Just(Step::PushFirst),
        2 => Just(Step::AnswerLate),
        1 => Just(Step::Release),
        1 => Just(Step::Unreachable),
        2 => Just(Step::Retry),
    ]
}

fn run_step(step: &Step, model: &mut Model, world: &mut World) {
    match *step {
        Step::Open(want) => {
            if model.open != want {
                model.open = want;
                model.follow();
                open(&world.hub, if want { INTEGRATIONS } else { GENERAL });
            }
        }
        Step::Connect(kind) => {
            if model.acts() && kind != 2 {
                model.ask(if kind == 0 { Op::Good } else { Op::Refused }, "connect");
            } else if model.acts() {
                model.error = BLANK;
            }
            let bot = ["xoxb-prop-bot", REFUSED_BOT, "  "][kind as usize];
            world.hub.dispatch(
                "slackSettings.connect",
                json!({"botToken": bot, "appToken": APP}),
            );
        }
        Step::Disconnect => {
            if model.acts() {
                model.ask(Op::Disconnect, "disconnect");
            }
            world.hub.dispatch("slackSettings.disconnect", json!({}));
        }
        Step::CopyManifest => {
            if model.acts() {
                model.ask(Op::Manifest, "manifest");
            }
            world.hub.dispatch("slackSettings.copyManifest", json!({}));
        }
        Step::Drop => {
            if !model.mc.tokens_set {
                return;
            }
            model.mc.state = if model.mc.state == "connected" {
                "reconnecting"
            } else {
                "connected"
            };
            model.pushed();
            world.slack.state = model.mc.state;
            world.broadcast();
        }
        Step::Elsewhere(connects) => {
            model.mc = if connects { CONNECTED } else { OFF };
            model.pushed();
            world.slack = model.mc.clone();
            world.broadcast();
        }
        Step::Hold => {
            if model.holding {
                return;
            }
            model.holding = true;
            world.holding = true;
        }
        Step::AnswerOne => {
            let Some(call) = model.held.pop_front() else {
                return;
            };
            model.perform(&call);
            let index = world.held.pop_front().expect("held in step");
            world.perform(index);
        }
        Step::PushFirst => {
            let Some(mut call) = model.held.pop_front() else {
                return;
            };
            model.act(&call);
            call.said = model.mc.clone();
            if call.op != Op::Manifest {
                model.pushed();
            }
            model.late.push_back(call);
            let index = world.held.pop_front().expect("held in step");
            let op = world.op_of(index);
            let result = world.act(op);
            if op != Op::Manifest {
                world.broadcast();
            }
            world.late.push_back((index, result));
        }
        Step::AnswerLate => {
            let Some(call) = model.late.pop_front() else {
                return;
            };
            model.answer(&call);
            let (index, result) = world.late.pop_front().expect("late in step");
            world.reply(index, result);
        }
        Step::Release => {
            if !model.holding {
                return;
            }
            model.holding = false;
            let held: Vec<Held> = model.held.drain(..).collect();
            for call in &held {
                model.perform(call);
            }
            let late: Vec<Held> = model.late.drain(..).collect();
            for call in &late {
                model.answer(call);
            }
            world.holding = false;
            let held: Vec<usize> = world.held.drain(..).collect();
            for index in held {
                world.perform(index);
            }
            let late: Vec<_> = world.late.drain(..).collect();
            for (index, result) in late {
                world.reply(index, result);
            }
        }
        Step::Unreachable => {
            model.unreachable = !model.unreachable;
            world.unreachable = model.unreachable;
        }
        Step::Retry => {
            if model.open && model.failed {
                model.follow();
            }
            world.hub.dispatch("slackSettings.retry", json!({}));
        }
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(48))]

    /// The Slack section is what the model says, however the page, the calls
    /// and the MC interleave.
    #[test]
    fn the_slack_section_is_what_the_model_says(steps in proptest::collection::vec(step(), 1..40)) {
        let mut world = World::new();
        let mut model = Model::new();
        prop_assert_eq!(world.section(), model.expected());
        for step in &steps {
            run_step(step, &mut model, &mut world);
            world.pump();
            let shown = world.section();
            prop_assert_eq!(&shown, &model.expected(), "after {:?}", step);
            prop_assert_eq!(
                world.copied.borrow().last().cloned().unwrap_or_default(),
                model.clipboard.clone(),
                "clipboard after {:?}", step
            );
            prop_assert_eq!(world.copied_toasts(), model.copied, "toasts after {:?}", step);
            let text = shown.to_string();
            prop_assert!(!text.contains(BOT) && !text.contains(APP) && !text.contains(REFUSED_BOT));
        }
    }
}

/// A window restored on Integrations showed no Slack section until the user
/// went elsewhere and back: the route was there before the controller
/// (tst_SlackSettingsRegression::aWindowRestoredOnIntegrationsShowsSlack).
#[test]
fn a_window_restored_on_integrations_shows_slack() {
    use crate::navigation::{ORIGIN, project, shell, state};
    let dir = state();
    std::fs::write(
        dir.path().join("shell-route.json"),
        json!({"kind": "settings", "section": "/settings/integrations"}).to_string(),
    )
    .unwrap();
    let hub = Hub::with(hal_c2_shell::Launch {
        mc_origin: Some(ORIGIN.into()),
        state_dir: Some(dir.path().to_owned()),
        ..hal_c2_shell::Launch::default()
    });
    hub.mc.set_ready(&hub.engine, true);
    shell(&hub, &[("a", "env-1")], vec![project("a", "p1")]);
    assert!(
        hub.mc
            .subscriptions()
            .iter()
            .any(|(_, s)| s["type"] == "slack"),
        "slack is followed"
    );
    hub.mc.frame(
        &hub.engine,
        "slack",
        "",
        json!({"t": "slack", "status": {"state": "connected", "tokensSet": true}}),
    );
    hub.advance(0);
    let shown = hub.published("slackSettings");
    assert_eq!(shown["open"], true);
    assert_eq!(shown["loaded"], true);
}
