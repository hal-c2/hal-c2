//! Settings → Review sandboxes as a state machine (desktop-qt's
//! tst_SandboxSettingsProp, ported): the user opens and leaves the page and
//! refreshes it; the MC's answer to the status read changes on its own and
//! the MC holds its answers to give them one by one or all at once, so an
//! answer can land after a newer read was asked or after the page was left.
//! The user runs what the status offers, another device starts an operation
//! of its own, an operation ends well, badly, or with this MC's reviews in the
//! way (or more of them than a yes named), the user agrees to stop them or
//! not; the MC runs one operation at a time and refuses a second, the user may
//! press an action again before the first run's frame lands (before or after
//! its reply, or after a frame from before the run), the connection may drop
//! between a run's reply and its first frame, the MC may restart while a run
//! this page asked for goes or not (numbering above every run before, or below
//! when its clock went back), and another device may run an operation to its
//! end while the connection is down. After every step the published section is
//! what the model says: the latest read's answer, loading while one is out;
//! the operation as the openShell shape last said while the page was open;
//! and a question only about an outcome this page asked for.

mod common;

use std::collections::HashSet;
use std::rc::Rc;

use common::{FakeMc, shell};
use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::{McError, SubId};
use ljos::prelude::Engine;
use proptest::prelude::*;
use serde_json::json;

const EMPTY: &str = "import QtQuick\nItem {}\n";
const FAILURE: &str = "OpenShell's status did not answer within 20 seconds.";
const BUSY: &str = "OpenShell's install is already running on this MC.";
const RESTARTED: &str = "The MC lost track of the run; check the status before trying again.";
const OPERATIONS: [&str; 3] = ["install", "check", "uninstall"];
const SANDBOXES: &str = "/settings/sandboxes";
const GENERAL: &str = "/settings/general";

/// How an operation ends. Stops: it would stop a review; Changed: a yes named
/// fewer reviews than run now.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Outcome {
    None,
    Ok,
    Stops,
    Fails,
    Changed,
}

const ENDINGS: [Outcome; 4] = [
    Outcome::Ok,
    Outcome::Stops,
    Outcome::Fails,
    Outcome::Changed,
];

fn asks(outcome: Outcome) -> bool {
    matches!(outcome, Outcome::Stops | Outcome::Changed)
}

fn named(outcome: Outcome) -> Json {
    if outcome == Outcome::Changed {
        json!(["review-a", "review-b"])
    } else {
        json!(["review-a"])
    }
}

/// The openShell shape's state: the operation running or last run.
#[derive(Clone, Debug, PartialEq)]
struct Operation {
    name: String,
    running: bool,
    outcome: Outcome,
    /// The MC's number for it; the model's are 0.
    run: i64,
}

impl Operation {
    fn none(run: i64) -> Operation {
        Operation {
            name: String::new(),
            running: false,
            outcome: Outcome::None,
            run,
        }
    }

    fn of(name: &str, running: bool, outcome: Outcome) -> Operation {
        Operation {
            name: name.into(),
            running,
            outcome,
            run: 0,
        }
    }
}

/// What the MC's status says when it answers.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Answer {
    Unsupported,
    NotInstalled,
    Ready,
    Fails,
}

const ANSWERS: [Answer; 4] = [
    Answer::Unsupported,
    Answer::NotInstalled,
    Answer::Ready,
    Answer::Fails,
];

fn status_json(answer: Answer) -> Json {
    let ready = answer == Answer::Ready;
    let actions = match answer {
        Answer::NotInstalled => json!([{"operation": "install", "label": "Install"}]),
        Answer::Ready => json!([{"operation": "check", "label": "Check"},
                                {"operation": "uninstall", "label": "Uninstall"}]),
        _ => json!([]),
    };
    let problems = match answer {
        Answer::Unsupported => json!([{"code": "intel-mac",
            "message": "OpenShell supports Apple Silicon Macs only."}]),
        Answer::NotInstalled => json!([{"code": "not-installed",
            "message": "Run `hal-c2-service openshell install` to install it."}]),
        _ => json!([]),
    };
    json!({"supported": answer != Answer::Unsupported, "ready": ready,
        "mode": if ready { json!("managed") } else { Json::Null },
        "version": if ready { json!("0.1.7") } else { Json::Null },
        "pinnedVersion": "0.1.7", "problems": problems, "actions": actions,
        "canManage": true, "manageReason": null})
}

fn operation_json(operation: &Operation) -> Json {
    let result = match operation.outcome {
        Outcome::None => Json::Null,
        Outcome::Ok => json!({"ok": true, "code": null, "message": "Done.", "sandboxes": null}),
        Outcome::Stops => json!({"ok": false, "code": "sandboxes-running",
            "message": "1 of this MC's review sandboxes is on the gateway.",
            "sandboxes": 1, "drain": named(Outcome::Stops)}),
        Outcome::Changed => json!({"ok": false, "code": "sandboxes-changed",
            "message": "The running reviews changed since you confirmed.",
            "sandboxes": 2, "drain": named(Outcome::Changed)}),
        Outcome::Fails => json!({"ok": false, "code": "failed",
            "message": "It failed.", "sandboxes": null}),
    };
    json!({"operation": if operation.name.is_empty() { Json::Null } else { json!(operation.name) },
        "run": operation.run, "running": operation.running, "steps": [], "result": result})
}

/// What the model says the page is.
#[derive(Clone, Debug)]
struct Model {
    open: bool,
    mc: Answer,
    holding: bool,
    /// The reads the MC holds, oldest first.
    held: Vec<i32>,
    /// The latest read.
    asked: i32,
    loading: bool,
    landed: bool,
    /// What the latest read's answer said, once landed.
    said: Answer,
    /// The MC's.
    mc_operation: Operation,
    /// The page's: the MC's while open, as it was when left.
    shown: Operation,
    /// The operation this page asked for, until its outcome.
    asked_for: String,
    /// The operation a yes reruns with drain.
    confirm: String,
    /// The reviews the yes names.
    drain: Json,
    refusal: String,
}

impl Model {
    fn new() -> Model {
        Model {
            open: false,
            mc: Answer::NotInstalled,
            holding: false,
            held: Vec::new(),
            asked: 0,
            loading: false,
            landed: false,
            said: Answer::NotInstalled,
            mc_operation: Operation::none(0),
            shown: Operation::none(0),
            asked_for: String::new(),
            confirm: String::new(),
            drain: json!([]),
            refusal: String::new(),
        }
    }

    fn offers(&self, operation: &str) -> bool {
        if !self.landed {
            return false;
        }
        match self.said {
            Answer::NotInstalled => operation == "install",
            Answer::Ready => operation == "check" || operation == "uninstall",
            _ => false,
        }
    }

    /// Whether pressing `operation` runs it: only what the status offers, on
    /// the page, while none runs.
    fn runs(&self, operation: &str) -> bool {
        self.open && self.offers(operation) && !self.shown.running
    }

    /// The user's, or a yes': the MC refuses while one runs.
    fn run(&mut self, operation: &str) {
        self.asked_for = operation.into();
        self.refusal.clear();
        self.confirm.clear();
        if self.mc_operation.running {
            self.asked_for.clear();
            self.refusal = BUSY.into();
            return;
        }
        self.mc_operation = Operation::of(operation, true, Outcome::None);
        if self.open {
            self.shown = self.mc_operation.clone();
        }
    }

    /// The MC's operation ends; on the page, an outcome it asked for may
    /// want a yes, and the status is read again.
    fn finish(&mut self, outcome: Outcome) {
        self.mc_operation.running = false;
        self.mc_operation.outcome = outcome;
        if self.open {
            self.shown = self.mc_operation.clone();
            if !self.asked_for.is_empty() && self.asked_for == self.mc_operation.name {
                self.asked_for.clear();
                if asks(outcome) {
                    self.confirm = self.mc_operation.name.clone();
                    self.drain = named(outcome);
                }
            }
            self.ask();
        }
    }

    fn ask(&mut self) {
        self.loading = true;
        self.asked += 1;
        if self.holding {
            self.held.push(self.asked);
        } else {
            self.answer(self.asked);
        }
    }

    /// Only the latest read lands.
    fn answer(&mut self, read: i32) {
        if read != self.asked {
            return;
        }
        self.loading = false;
        self.landed = true;
        self.said = self.mc;
    }

    fn expected(&self) -> Json {
        let (state, problems) = if self.landed {
            match self.said {
                Answer::Unsupported => ("unsupported", json!(["intel-mac"])),
                Answer::NotInstalled => ("attention", json!(["not-installed"])),
                Answer::Ready => ("ready", json!([])),
                Answer::Fails => ("error", json!([])),
            }
        } else {
            ("loading", json!([]))
        };
        let operation = if self.shown.name.is_empty() {
            Json::Null
        } else {
            json!({"operation": self.shown.name, "running": self.shown.running,
            "ok": if self.shown.running || self.shown.outcome == Outcome::None {
                Json::Null
            } else {
                json!(self.shown.outcome == Outcome::Ok)
            }})
        };
        json!({"loading": self.loading, "state": state,
            "error": if self.landed && self.said == Answer::Fails { json!(FAILURE) } else { Json::Null },
            "problems": problems, "busy": self.shown.running, "operation": operation,
            "confirm": !self.confirm.is_empty(),
            "refusal": if self.refusal.is_empty() { Json::Null } else { json!(self.refusal) }})
    }
}

/// The app on a fake MC, with a gateway the test plays: it answers status
/// reads (all at once, or when told while it holds them), runs one operation
/// at a time and says each change on the openShell shape.
struct World {
    engine: Engine,
    mc: Rc<FakeMc>,
    answer: Answer,
    holding: bool,
    operation: Operation,
    /// The MC's number for the latest run, or when it started if it ran none
    /// since, and the smallest it has given: an MC whose clock went back
    /// starts below it.
    last_run: i64,
    lowest: i64,
    runs: Vec<Json>,
    holding_frames: bool,
    held_frames: Vec<Json>,
    greeted: HashSet<SubId>,
}

impl World {
    fn new() -> World {
        let mc = Rc::new(FakeMc::default());
        let (engine, _) = shell(EMPTY, mc.clone());
        let last_run = 1_000_000_000;
        World {
            engine,
            mc,
            answer: Answer::NotInstalled,
            holding: false,
            operation: Operation::none(last_run),
            last_run,
            lowest: last_run,
            runs: Vec::new(),
            holding_frames: false,
            held_frames: Vec::new(),
            greeted: HashSet::new(),
        }
    }

    fn section(&self) -> Json {
        Bridge::of(&self.engine)
            .published(&self.engine, "sandboxSettings")
            .unwrap_or(Json::Null)
    }

    fn dispatch(&self, action: &str, payload: Json) {
        Bridge::of(&self.engine).dispatch(&self.engine, action, payload);
    }

    fn navigate(&mut self, to: &str) {
        self.dispatch("settings.navigate", json!({"to": to}));
        self.pump();
    }

    fn reply_read(&self, index: usize) {
        let result = if self.answer == Answer::Fails {
            Err(McError::new(FAILURE))
        } else {
            Ok(status_json(self.answer))
        };
        self.mc.reply(&self.engine, index, result);
    }

    /// The MC says its state to each subscription not greeted yet, as the
    /// shape's first frame, then handles every call it has: reads unless it
    /// holds them, and runs, in order.
    fn pump(&mut self) {
        self.greet();
        loop {
            let mut progress = false;
            let calls = self.mc.calls.borrow().len();
            for i in 0..calls {
                if !self.mc.is_pending(i) {
                    continue;
                }
                let (method, payload) = {
                    let calls = self.mc.calls.borrow();
                    (calls[i].1.clone(), calls[i].2.clone())
                };
                match method.as_str() {
                    "server.getOpenShellStatus" if !self.holding => {
                        self.reply_read(i);
                        progress = true;
                    }
                    "server.runOpenShellOperation" => {
                        self.runs.push(payload.clone());
                        if self.operation.running {
                            self.mc.reply(&self.engine, i, Err(McError::new(BUSY)));
                        } else {
                            let name = payload["operation"].as_str().unwrap_or("");
                            let next = self.start(name);
                            self.mc.reply(&self.engine, i, Ok(operation_json(&next)));
                            self.emit(next);
                        }
                        progress = true;
                    }
                    _ => {}
                }
                if progress {
                    break;
                }
            }
            if !progress {
                break;
            }
        }
    }

    fn greet(&mut self) {
        for (id, shape) in self.mc.subscriptions() {
            if shape["type"] == "openShell" && self.greeted.insert(id) {
                self.mc
                    .frame_to(&self.engine, id, self.frame(&self.operation));
            }
        }
    }

    fn frame(&self, operation: &Operation) -> Json {
        json!({"t": "openShell", "operation": operation_json(operation)})
    }

    /// A run the MC starts, with the next number.
    fn start(&mut self, name: &str) -> Operation {
        self.last_run += 1;
        Operation {
            name: name.into(),
            running: true,
            outcome: Outcome::None,
            run: self.last_run,
        }
    }

    /// The MC's operation changes, and everyone following the shape hears it.
    fn emit(&mut self, next: Operation) {
        self.operation = next;
        let frame = self.frame(&self.operation);
        if self.holding_frames {
            self.held_frames.push(frame);
        } else {
            self.mc.frame(&self.engine, "openShell", "env-1", frame);
        }
    }

    fn release_frames(&mut self) {
        self.holding_frames = false;
        for frame in std::mem::take(&mut self.held_frames) {
            self.mc.frame(&self.engine, "openShell", "env-1", frame);
        }
    }

    /// The connection dropped and came back: each follower's first frame is
    /// the MC's state then.
    fn reconnect(&mut self) {
        let frame = self.frame(&self.operation);
        self.mc.frame(&self.engine, "openShell", "env-1", frame);
        self.pump();
    }

    fn release(&mut self) {
        self.holding = false;
        self.pump();
    }

    fn shown(&self) -> Json {
        let section = self.section();
        let problems: Vec<Json> = section["problems"]
            .as_array()
            .into_iter()
            .flatten()
            .map(|p| p["code"].clone())
            .collect();
        let operation = match section.get("operation") {
            Some(operation) if !operation.is_null() => {
                let result = &operation["result"];
                json!({"operation": operation["operation"], "running": operation["running"],
                    "ok": if result.is_null() { Json::Null } else { json!(result["ok"].as_bool() == Some(true)) }})
            }
            _ => Json::Null,
        };
        json!({"loading": section["loading"], "state": section["state"],
            "error": section["error"], "problems": problems, "busy": section["busy"],
            "operation": operation, "confirm": !section["confirm"].is_null(),
            "refusal": section["refusal"]})
    }

    fn run_count(&self) -> usize {
        self.runs.len()
    }

    fn read_count(&self) -> usize {
        self.mc
            .calls
            .borrow()
            .iter()
            .filter(|call| call.1 == "server.getOpenShellStatus")
            .count()
    }

    /// Answers the status reads out, unless the MC holds them, and nothing
    /// else: a run still waiting for its reply stays waiting.
    fn answer_reads(&self) {
        if self.holding {
            return;
        }
        while let Some(index) = self.mc.pending("server.getOpenShellStatus") {
            self.reply_read(index);
        }
    }
}

#[derive(Clone, Debug)]
enum Step {
    Open(bool),
    Refresh,
    Change(Answer),
    Hold,
    AnswerOne,
    Release,
    Run(&'static str),
    Twice(&'static str, bool),
    Stale(&'static str, &'static str, Outcome),
    Dropped(&'static str, Outcome),
    Restarted {
        operation: &'static str,
        press: bool,
        seen: bool,
        back: bool,
    },
    Elsewhere(&'static str),
    Missed(&'static str, Outcome, Answer),
    Finish(Outcome),
    /// The user runs an operation, and the MC says it ran and ended before
    /// its reply names the run.
    FramesFirst(&'static str, Outcome),
    Confirm,
    Cancel,
}

fn operation() -> impl Strategy<Value = &'static str> {
    proptest::sample::select(&OPERATIONS[..])
}

fn ending() -> impl Strategy<Value = Outcome> {
    proptest::sample::select(&ENDINGS[..])
}

fn answer() -> impl Strategy<Value = Answer> {
    proptest::sample::select(&ANSWERS[..])
}

fn step() -> impl Strategy<Value = Step> {
    prop_oneof![
        2 => any::<bool>().prop_map(Step::Open),
        2 => Just(Step::Refresh),
        2 => answer().prop_map(Step::Change),
        1 => Just(Step::Hold),
        2 => Just(Step::AnswerOne),
        1 => Just(Step::Release),
        2 => operation().prop_map(Step::Run),
        1 => (operation(), any::<bool>()).prop_map(|(o, a)| Step::Twice(o, a)),
        1 => (operation(), operation(), ending()).prop_map(|(o, f, e)| Step::Stale(o, f, e)),
        1 => (operation(), ending()).prop_map(|(o, e)| Step::Dropped(o, e)),
        1 => (operation(), any::<bool>(), any::<bool>(), any::<bool>())
            .prop_map(|(operation, press, seen, back)| Step::Restarted { operation, press, seen, back }),
        1 => operation().prop_map(Step::Elsewhere),
        1 => (operation(), ending(), answer()).prop_map(|(o, e, a)| Step::Missed(o, e, a)),
        2 => ending().prop_map(Step::Finish),
        1 => (operation(), ending()).prop_map(|(o, e)| Step::FramesFirst(o, e)),
        1 => Just(Step::Confirm),
        1 => Just(Step::Cancel),
    ]
}

fn check(model: &Model, world: &World, after: &Step) -> Result<(), TestCaseError> {
    prop_assert_eq!(world.shown(), model.expected(), "after {:?}", after);
    Ok(())
}

fn run_step(model: &mut Model, world: &mut World, step: &Step) -> Result<(), TestCaseError> {
    match step {
        Step::Open(open) => {
            if model.open != *open {
                model.open = *open;
                if *open {
                    model.shown = model.mc_operation.clone();
                    model.ask();
                } else {
                    model.asked_for.clear();
                    model.confirm.clear();
                    model.refusal.clear();
                }
            }
            world.navigate(if *open { SANDBOXES } else { GENERAL });
        }
        Step::Refresh => {
            model.ask();
            world.dispatch("sandboxSettings.refresh", json!({}));
            world.pump();
        }
        Step::Change(answer) => {
            model.mc = *answer;
            world.answer = *answer;
        }
        Step::Hold => {
            if model.holding {
                return Ok(());
            }
            model.holding = true;
            world.holding = true;
        }
        Step::AnswerOne => {
            if model.held.is_empty() {
                return Ok(());
            }
            let read = model.held.remove(0);
            model.answer(read);
            let index = world
                .mc
                .pending("server.getOpenShellStatus")
                .expect("a held read");
            world.reply_read(index);
            world.pump();
        }
        Step::Release => {
            if !model.holding {
                return Ok(());
            }
            model.holding = false;
            for read in std::mem::take(&mut model.held) {
                model.answer(read);
            }
            world.release();
        }
        Step::Run(operation) => {
            let runs = model.runs(operation);
            if runs {
                model.run(operation);
            }
            let before = world.run_count();
            world.dispatch("sandboxSettings.run", json!({"operation": operation}));
            world.pump();
            check(model, world, &Step::Run(operation))?;
            // Nothing but the operation goes to the MC.
            prop_assert_eq!(world.run_count(), before + usize::from(runs));
            if runs {
                prop_assert_eq!(world.runs.last().unwrap(), &json!({"operation": operation}));
            }
            return Ok(());
        }
        Step::Twice(operation, after_reply) => {
            let runs = model.runs(operation);
            if runs {
                model.run(operation);
            }
            let before = world.run_count();
            let payload = json!({"operation": operation});
            world.holding_frames = true;
            world.dispatch("sandboxSettings.run", payload.clone());
            // The MC answers in order, so what follows lands after the reply.
            if *after_reply {
                world.pump();
            }
            world.dispatch("sandboxSettings.run", payload);
            world.pump();
            world.release_frames();
            world.pump();
            check(model, world, step)?;
            prop_assert_eq!(world.run_count(), before + usize::from(runs));
            return Ok(());
        }
        Step::Stale(operation, frame, outcome) => {
            let runs = model.runs(operation);
            if runs {
                model.run(operation);
            }
            let before = world.run_count();
            let payload = json!({"operation": operation});
            if runs {
                // Numbered as the MC's operation then; an MC that ran none
                // since it started shows none.
                let mut old = Operation::of(frame, false, *outcome);
                if world.operation.name.is_empty() {
                    old = Operation::none(0);
                }
                old.run = world.last_run;
                world.holding_frames = true;
                world.dispatch("sandboxSettings.run", payload.clone());
                world.pump();
                let stale = world.frame(&old);
                world.mc.frame(&world.engine, "openShell", "env-1", stale);
                world.pump();
                world.dispatch("sandboxSettings.run", payload);
                world.pump();
                world.release_frames();
                world.pump();
            } else {
                world.dispatch("sandboxSettings.run", payload);
                world.pump();
            }
            check(model, world, step)?;
            prop_assert_eq!(world.run_count(), before + usize::from(runs));
            return Ok(());
        }
        Step::Dropped(operation, outcome) => {
            // A read out would be lost with the connection.
            if model.holding {
                return Ok(());
            }
            let runs = model.runs(operation);
            if runs {
                model.run(operation);
                model.mc_operation.running = false;
                model.mc_operation.outcome = *outcome;
                model.shown = model.mc_operation.clone();
                model.asked_for.clear();
                if asks(*outcome) {
                    model.confirm = (*operation).into();
                    model.drain = named(*outcome);
                }
                model.ask();
            }
            let before = world.run_count();
            world.dispatch("sandboxSettings.run", json!({"operation": operation}));
            if runs {
                world.holding_frames = true;
                // The MC answers in order, so the reply lands, its frame held.
                world.pump();
                world.held_frames.clear();
                world.holding_frames = false;
                world.operation.running = false;
                world.operation.outcome = *outcome;
                world.reconnect();
            } else {
                world.pump();
            }
            check(model, world, step)?;
            prop_assert_eq!(world.run_count(), before + usize::from(runs));
            return Ok(());
        }
        Step::Restarted {
            operation,
            press,
            seen,
            back,
        } => {
            // A read out would be lost with the connection.
            if model.holding {
                return Ok(());
            }
            let runs = *press && model.runs(operation);
            if runs {
                model.run(operation);
            }
            let asked_before = !model.asked_for.is_empty();
            model.mc_operation = Operation::none(0);
            if model.open {
                let ended = model.shown.running;
                model.shown = model.mc_operation.clone();
                if !model.asked_for.is_empty() {
                    model.asked_for.clear();
                    model.refusal = RESTARTED.into();
                }
                // With its clock back the restart is told by the number going
                // below the last frame's, and the status is read again even
                // with no run seen going.
                if ended || *back {
                    model.ask();
                }
            }
            let _ = asked_before;
            if runs {
                world.holding_frames = true;
                world.dispatch("sandboxSettings.run", json!({"operation": operation}));
                world.pump();
                if *seen {
                    world.release_frames();
                    world.pump();
                }
            }
            world.held_frames.clear();
            world.holding_frames = false;
            if *back {
                world.lowest -= 1000;
                world.last_run = world.lowest;
            } else {
                world.last_run += 1000;
            }
            world.operation = Operation::none(world.last_run);
            if model.open {
                world.reconnect();
            } else {
                world.pump();
            }
        }
        Step::Elsewhere(operation) => {
            if model.mc_operation.running {
                return Ok(());
            }
            model.mc_operation = Operation::of(operation, true, Outcome::None);
            if model.open {
                model.shown = model.mc_operation.clone();
            }
            let next = world.start(operation);
            world.emit(next);
        }
        Step::Missed(operation, outcome, answer) => {
            if model.holding || model.mc_operation.running {
                return Ok(());
            }
            model.mc = *answer;
            model.mc_operation = Operation::of(operation, false, *outcome);
            if model.open {
                model.shown = model.mc_operation.clone();
                model.ask();
            }
            world.answer = *answer;
            world.last_run += 1;
            world.operation = Operation {
                name: (*operation).into(),
                running: false,
                outcome: *outcome,
                run: world.last_run,
            };
            if model.open {
                world.reconnect();
            }
            world.pump();
            check(model, world, step)?;
            // Again, as the same run: the status was read for it once.
            if model.open {
                let again = world.operation.clone();
                world.emit(again);
                world.pump();
            }
        }
        Step::Finish(outcome) => {
            if !model.mc_operation.running {
                return Ok(());
            }
            model.finish(*outcome);
            let reads = world.read_count();
            let mut ended = world.operation.clone();
            ended.running = false;
            ended.outcome = *outcome;
            world.emit(ended);
            world.pump();
            check(model, world, step)?;
            // The status is read once for the run's end, on the page.
            prop_assert_eq!(world.read_count(), reads + usize::from(model.open));
            return Ok(());
        }
        Step::FramesFirst(operation, outcome) => {
            // Finish is the control: there the reply lands first.
            if !model.runs(operation) {
                return Ok(());
            }
            model.run(operation);
            model.finish(*outcome);
            let reads = world.read_count();
            let before = world.run_count();
            world.dispatch("sandboxSettings.run", json!({"operation": operation}));
            let index = world
                .mc
                .pending("server.runOpenShellOperation")
                .expect("the run goes to the MC");
            world.runs.push(world.mc.calls.borrow()[index].2.clone());
            let started = world.start(operation);
            world.emit(started.clone());
            let mut ended = started.clone();
            ended.running = false;
            ended.outcome = *outcome;
            world.emit(ended);
            world.answer_reads();
            // The run is not named yet: the page shows the frame and reads
            // the status for its end, but stays busy and asks nothing.
            let mut waiting = model.expected();
            waiting["busy"] = json!(true);
            waiting["confirm"] = json!(false);
            prop_assert_eq!(world.shown(), waiting, "before the reply of {:?}", step);
            prop_assert_eq!(world.read_count(), reads + 1);
            world
                .mc
                .reply(&world.engine, index, Ok(operation_json(&started)));
            world.pump();
            check(model, world, step)?;
            prop_assert_eq!(world.read_count(), reads + 1);
            prop_assert_eq!(world.run_count(), before + 1);
            prop_assert_eq!(world.runs.last().unwrap(), &json!({"operation": operation}));
            return Ok(());
        }
        Step::Confirm => {
            let confirm = model.confirm.clone();
            let drain = model.drain.clone();
            let sends = !confirm.is_empty() && !model.shown.running;
            if sends {
                model.run(&confirm);
            }
            let before = world.run_count();
            world.dispatch("sandboxSettings.confirm", Json::Null);
            world.pump();
            check(model, world, step)?;
            if sends {
                prop_assert_eq!(world.run_count(), before + 1);
                prop_assert_eq!(
                    world.runs.last().unwrap(),
                    &json!({"operation": confirm, "drain": drain})
                );
            } else {
                prop_assert_eq!(world.run_count(), before);
            }
            return Ok(());
        }
        Step::Cancel => {
            model.confirm.clear();
            world.dispatch("sandboxSettings.cancel", json!({}));
        }
    }
    world.pump();
    check(model, world, step)
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 24, ..ProptestConfig::default() })]

    #[test]
    fn the_review_sandboxes_section_is_the_latest_reads_answer_and_the_mcs_operation(
        steps in proptest::collection::vec(step(), 1..30)
    ) {
        let mut world = World::new();
        let mut model = Model::new();
        world.pump();
        check(&model, &world, &Step::Cancel)?;
        for step in &steps {
            run_step(&mut model, &mut world, step)?;
        }
    }
}
