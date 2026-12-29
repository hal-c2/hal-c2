//! An instance's environment variables in Settings → Providers
//! (features/settings/providers-panel.feature): the rows the user edits,
//! merged with settings another client may change between an edit, its save
//! and the answer.
//!
//! The environment here keeps secrets as the MC does (`HalC2.ProviderSecrets`):
//! it seals their values and shows them redacted. Its settings pushes come in
//! order, before or after the answer to the save they are of, but before the
//! answer to any later save.

use std::collections::{BTreeMap, BTreeSet, VecDeque};

use hal_c2_shell::json::Json;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::page::{READ, WRITE, failure};
use crate::provider_settings::{card, opened, provider, stale};

const CODEX: &str = "codex";
/// The last one no environment can use.
const NAMES: [&str; 5] = ["KEPT", "PLAIN", "MINE", "THEIRS", "1BAD"];

#[derive(Clone, Debug)]
enum Step {
    Add,
    Name(usize, usize),
    /// A value of its own, or an emptied one.
    Value(usize, bool),
    Sensitive(usize, bool),
    /// Points the row at a secret provider, or asks for a value again.
    Secret(usize, bool),
    Remove(usize),
    /// Another client saves a variable, as a secret or in plain text.
    TheySet(usize, bool),
    TheyRemove(usize),
    /// Another client removes a variable and, once the page has heard that,
    /// saves a secret of its name.
    TheyRenew(usize),
    /// The oldest read is answered.
    Read,
    /// The oldest write is accepted or refused (a stale one always is), its
    /// settings pushed before the answer or left for a `Push`.
    Write(bool, bool),
    Push,
}

fn step() -> impl Strategy<Value = Step> {
    let row = 0..4usize;
    let theirs = 0..NAMES.len() - 1;
    prop_oneof![
        3 => Just(Step::Add),
        6 => (row.clone(), 0..NAMES.len()).prop_map(|(r, n)| Step::Name(r, n)),
        5 => (row.clone(), prop::bool::weighted(0.8)).prop_map(|(r, v)| Step::Value(r, v)),
        2 => (row.clone(), any::<bool>()).prop_map(|(r, on)| Step::Sensitive(r, on)),
        2 => (row.clone(), any::<bool>()).prop_map(|(r, on)| Step::Secret(r, on)),
        2 => row.prop_map(Step::Remove),
        3 => (theirs.clone(), any::<bool>()).prop_map(|(n, s)| Step::TheySet(n, s)),
        2 => theirs.clone().prop_map(Step::TheyRemove),
        2 => theirs.prop_map(Step::TheyRenew),
        7 => Just(Step::Read),
        7 => (prop::bool::weighted(0.8), any::<bool>()).prop_map(|(ok, first)| Step::Write(ok, first)),
        5 => Just(Step::Push),
    ]
}

/// A row the user edited, as shown since.
#[derive(Clone, Debug)]
struct Typed {
    row: Json,
    /// It waits for a new value of a stored secret.
    waits: bool,
    /// The name of that secret, while it is the one the row was made of.
    stored: Option<String>,
    /// The environment has held it as typed.
    landed: bool,
    /// Another client saved or removed one of its name since.
    theirs: bool,
}

impl Typed {
    fn new(row: Json, waits: bool, stored: Option<String>) -> Self {
        Typed {
            row,
            waits,
            stored,
            landed: false,
            theirs: false,
        }
    }

    fn complete(&self) -> bool {
        !self.waits && self.row["invalid"] == false && self.row["name"] != ""
    }
}

struct Model {
    hub: Hub,
    _dir: tempfile::TempDir,
    /// The environment's variables, a secret's value in `value`, and version.
    held: Vec<Json>,
    version: i64,
    /// The settings not pushed yet.
    pushes: VecDeque<Vec<Json>>,
    /// The variables the page was told of last.
    heard: Vec<Json>,
    typed: Vec<Typed>,
    /// The names the user edited, saved under or removed, until that is saved
    /// and heard.
    touched: BTreeSet<String>,
    /// What the environment holds under the names the user has not touched,
    /// or that another client removed it.
    kept: BTreeMap<String, Option<Json>>,
    /// The last save was refused, or one before it was after it was sent.
    failed: bool,
    /// The last edit asked for a save: no row had a name that cannot be used.
    sent: bool,
    values: usize,
}

fn variable(name: &str, value: &str, sensitive: bool) -> Json {
    json!({"name": name, "value": value, "sensitive": sensitive})
}

fn is_reference(variable: &Json) -> bool {
    variable["secret"].is_object()
}

/// A variable as the environment tells it to clients: a secret redacted.
fn told(variable: &Json) -> Json {
    let mut told = variable.clone();
    if variable["sensitive"] == true && variable["value"] != "" {
        told["value"] = json!("");
        told["valueRedacted"] = json!(true);
    }
    told
}

fn find<'a>(held: &'a [Json], name: &str) -> Option<&'a Json> {
    held.iter().find(|v| v["name"] == name)
}

/// What a shown row and a told variable have in common.
fn row_of(variable: &Json) -> [Json; 5] {
    let secret = is_reference(variable);
    [
        variable["name"].clone(),
        variable["value"].clone(),
        json!(secret || variable["sensitive"] == true),
        json!(!secret && variable["valueRedacted"] == true),
        variable["secret"].clone(),
    ]
}

fn row_shown(row: &Json) -> [Json; 5] {
    ["name", "value", "sensitive", "redacted", "secret"].map(|key| row[key].clone())
}

impl Model {
    fn new() -> Self {
        let held = vec![
            variable("KEPT", "first", true),
            variable("PLAIN", "p", false),
        ];
        let (hub, dir) = opened(settings(&held), vec![provider(CODEX, CODEX)], true);
        let kept = by_name(&held);
        Model {
            hub,
            _dir: dir,
            heard: held.iter().map(told).collect(),
            held,
            version: 1,
            pushes: VecDeque::new(),
            typed: Vec::new(),
            touched: BTreeSet::new(),
            kept,
            failed: false,
            sent: true,
            values: 0,
        }
    }

    fn rows(&self) -> Vec<Json> {
        card(&self.hub, CODEX)["variables"]
            .as_array()
            .unwrap()
            .clone()
    }

    fn pending(&self, method: &str) -> Option<usize> {
        self.hub.mc.pending_on("env-1", method)
    }

    fn value(&mut self) -> String {
        self.values += 1;
        format!("v{}", self.values)
    }

    fn touch(&mut self, name: &str) {
        self.touched.insert(name.to_owned());
        self.kept.remove(name);
    }

    // ---- The user ----

    fn act(&self, command: &str, mut payload: Json) {
        payload["instanceId"] = json!(CODEX);
        self.hub
            .dispatch(&format!("providerSettings.{command}"), payload);
    }

    fn add(&mut self) {
        self.act("addVariable", json!({}));
        let row = self.rows().pop().expect("the row added");
        self.typed.push(Typed::new(row, false, None));
    }

    /// Edits row `at` (or removes it: None). `replaces` tells whether the edit
    /// gives up the secret stored under the row.
    fn edit(&mut self, at: usize, edit: Option<Json>, replaces: bool) -> Result<(), TestCaseError> {
        let before = self.rows();
        let Some(row) = before.get(at).cloned() else {
            return Ok(());
        };
        let name = row["name"].as_str().unwrap().to_owned();
        let typed = self
            .typed
            .iter()
            .position(|t| t.row == row)
            .map(|i| self.typed.remove(i));
        // One that landed may show as the environment tells it since.
        self.typed
            .retain(|t| !(t.landed && t.row["name"] == row["name"]));
        let (waited, stored) = match &typed {
            Some(typed) => (typed.waits, typed.stored.clone()),
            None if row["redacted"] == true => (true, Some(name.clone())),
            None => (false, None),
        };
        // The environment's own row is the user's from here, a stored secret
        // only once they replace it.
        match &stored {
            Some(stored) if replaces => self.touch(stored),
            None if typed.is_none() => self.touch(&name),
            _ => {}
        }
        match edit {
            None => self.act("removeVariable", json!({"index": at})),
            Some(mut payload) => {
                payload["index"] = json!(at);
                self.act("variable", payload);
                let rows = self.rows();
                let now = rows.get(at).cloned().unwrap_or_default();
                let waits = now["notice"].as_str().is_some_and(|n| !n.is_empty());
                if !waited || replaces {
                    // Rows before it may have gone.
                    let now = rows.into_iter().find(|r| r["id"] == row["id"]);
                    prop_assert!(now.is_some(), "the edited row is gone: {}", row);
                    self.enter(Typed::new(now.unwrap(), false, None));
                } else if waits {
                    self.typed.push(Typed::new(now, true, stored));
                } else {
                    // Its old name back: the stored secret again, or what
                    // another client made of it.
                    prop_assert!(
                        stored.is_some() && (now["redacted"] == true || self.follows(&rows)),
                        "a stored secret left its row: {} -> {}",
                        row,
                        now
                    );
                }
            }
        }
        self.sent = self.rows().iter().all(|r| r["invalid"] == false);
        if self.sent {
            self.failed = false;
            let names: Vec<String> = self
                .typed
                .iter()
                .filter(|t| t.complete())
                .map(|t| t.row["name"].as_str().unwrap().to_owned())
                .collect();
            names.iter().for_each(|name| self.touch(name));
        }
        Ok(())
    }

    /// The user's row, once complete, is the variable of its name: another row
    /// of it goes, unless that waits for a value, and a row waiting to rename
    /// the secret of that name has none to rename.
    fn enter(&mut self, entered: Typed) {
        if entered.complete() {
            let name = entered.row["name"].clone();
            self.typed.retain(|t| t.waits || t.row["name"] != name);
            for typed in &mut self.typed {
                typed.stored.take_if(|stored| name == **stored);
            }
        }
        self.typed.push(entered);
    }

    /// Whether every row nobody types in is one the page was told of.
    fn follows(&self, rows: &[Json]) -> bool {
        rows.iter().all(|row| {
            self.typed.iter().any(|t| t.row == *row)
                || self.heard.iter().any(|v| row_of(v) == row_shown(row))
        })
    }

    fn user(&mut self, step: &Step) -> Result<(), TestCaseError> {
        let rows = self.rows();
        match step {
            Step::Add if rows.len() < 5 => self.add(),
            Step::Name(at, name) => {
                self.edit(*at, Some(json!({"name": NAMES[*name]})), false)?;
            }
            Step::Value(at, some) => {
                let value = if *some { self.value() } else { String::new() };
                self.edit(*at, Some(json!({"value": value})), *some)?;
            }
            Step::Sensitive(at, on) => {
                self.edit(*at, Some(json!({"sensitive": on})), false)?;
            }
            Step::Secret(at, true) => {
                let reference = json!({"provider": "vault", "reference": self.value()});
                self.edit(*at, Some(json!({"secret": reference})), true)?;
            }
            Step::Secret(at, false) => self.edit(*at, Some(json!({"secret": null})), false)?,
            Step::Remove(at) => self.edit(*at, None, true)?,
            _ => {}
        }
        Ok(())
    }

    // ---- The environment and its other clients ----

    fn hold(&mut self, held: Vec<Json>) {
        self.held = held.clone();
        self.version += 1;
        self.pushes.push_back(held);
    }

    fn they(&mut self, name: &str, theirs: Option<Json>) {
        let mut held = self.held.clone();
        match (held.iter().position(|v| v["name"] == name), &theirs) {
            (Some(at), Some(theirs)) => held[at] = theirs.clone(),
            (Some(at), None) => {
                held.remove(at);
            }
            (None, Some(theirs)) => held.push(theirs.clone()),
            (None, None) => return,
        }
        self.hold(held);
        for typed in self.typed.iter_mut().filter(|t| t.row["name"] == name) {
            typed.theirs = true;
        }
        if !self.touched.contains(name) {
            self.kept.insert(name.to_owned(), theirs);
        }
    }

    fn push(&mut self) {
        if let Some(held) = self.pushes.pop_front() {
            self.heard = held.iter().map(told).collect();
            for typed in &mut self.typed {
                let heard = &self.heard;
                typed.stored.take_if(|stored| {
                    find(heard, stored).is_none_or(|v| v["valueRedacted"] != true)
                });
            }
            self.hub.mc.frame(
                &self.hub.engine,
                "config",
                "",
                json!({"t": "config.settings", "settings": settings(&held)}),
            );
        }
    }

    fn read(&mut self) {
        if let Some(index) = self.pending(READ) {
            let answer = json!({"settings": settings(&self.held), "version": self.version});
            self.hub.mc.reply(&self.hub.engine, index, Ok(answer));
        }
    }

    fn write(&mut self, accepted: bool, push_first: bool) -> Result<(), TestCaseError> {
        let Some(index) = self.pending(WRITE) else {
            return Ok(());
        };
        while !self.pushes.is_empty() {
            self.push();
        }
        let payload = self.hub.mc.calls.borrow()[index].2.clone();
        if payload["version"] != json!(self.version) {
            let calls = self.hub.mc.calls.borrow().len();
            self.hub.mc.reply(&self.hub.engine, index, Err(stale()));
            // One that does not read again gave up.
            self.failed |= self.hub.mc.calls.borrow().len() == calls;
            return Ok(());
        }
        if !accepted {
            self.failed = true;
            self.hub
                .mc
                .reply(&self.hub.engine, index, Err(failure("Refused")));
            return Ok(());
        }
        let mut next = Vec::new();
        for sent in payload["settings"]["providerInstances"][CODEX]["environment"]
            .as_array()
            .into_iter()
            .flatten()
        {
            let name = sent["name"].as_str().unwrap();
            prop_assert!(find(&next, name).is_none(), "{} is saved twice", name);
            let before = find(&self.held, name);
            let secret = before.filter(|v| told(v)["valueRedacted"] == true);
            if sent["valueRedacted"] == true {
                prop_assert!(
                    secret.is_some() && sent["sensitive"] == true && sent["value"] == "",
                    "a stored secret that is not there: {} over {:?}",
                    sent,
                    before
                );
                next.push(secret.unwrap().clone());
                continue;
            }
            prop_assert!(
                secret.is_none()
                    || sent["value"] != ""
                    || is_reference(sent)
                    || self.touched.contains(name),
                "a stored secret saved as empty: {}",
                sent
            );
            next.push(sent.clone());
        }
        self.hold(next);
        if push_first {
            self.push();
        }
        self.hub.mc.reply(
            &self.hub.engine,
            index,
            Ok(json!({"version": self.version})),
        );
        Ok(())
    }

    fn quiet(&self) -> bool {
        self.pending(READ).is_none() && self.pending(WRITE).is_none() && self.pushes.is_empty()
    }

    // ---- What holds after every step ----

    fn check(&mut self) -> Result<(), TestCaseError> {
        for (name, theirs) in &self.kept {
            prop_assert_eq!(
                find(&self.held, name),
                theirs.as_ref(),
                "{} was changed, which the user did not touch: {:?}",
                name,
                self.held
            );
        }
        let rows = self.rows();
        let ids: BTreeSet<_> = rows.iter().map(|r| r["id"].as_u64()).collect();
        prop_assert!(
            ids.len() == rows.len() && !ids.contains(&None),
            "two rows of one id: {:?}",
            rows
        );
        for typed in &mut self.typed {
            typed.landed |= typed.complete()
                && find(&self.held, typed.row["name"].as_str().unwrap())
                    .is_some_and(|v| row_of(v) == row_shown(&typed.row));
            let shown = rows.contains(&typed.row)
                || typed.landed
                    && (typed.theirs || rows.iter().any(|r| r["name"] == typed.row["name"]));
            prop_assert!(shown, "{:?} was overwritten: {:?}", typed, rows);
        }
        // The last edit is saved and heard: only what is not complete is
        // still the user's.
        if self.quiet() && self.sent && !self.failed {
            self.touched.clear();
            self.kept = by_name(&self.held);
            self.typed.retain(|t| !t.complete());
            let mut theirs: Vec<_> = rows
                .iter()
                .filter(|r| !self.typed.iter().any(|t| t.row == **r))
                .map(row_shown)
                .collect();
            let waiting: Vec<&String> = self
                .typed
                .iter()
                .filter_map(|t| t.stored.as_ref())
                .collect();
            let mut held: Vec<_> = self
                .held
                .iter()
                .filter(|v| !waiting.iter().any(|name| v["name"] == **name))
                .map(|v| row_of(&told(v)))
                .collect();
            theirs.sort_by_key(|r| r[0].to_string());
            held.sort_by_key(|r| r[0].to_string());
            prop_assert_eq!(theirs, held, "the rows are not the environment's");
        }
        Ok(())
    }

    /// Every row filled in and one more edit made, then everything answered.
    fn finish(&mut self) -> Result<(), TestCaseError> {
        for at in 0..self.rows().len() {
            let row = self.rows()[at].clone();
            let waits = row["notice"] != "";
            if row["invalid"] == true || waits || row["name"] == "" {
                self.edit(at, Some(json!({"name": format!("FILLED_{at}")})), false)?;
                let value = self.value();
                self.edit(at, Some(json!({"value": value})), true)?;
            }
        }
        self.add();
        let last = self.rows().len() - 1;
        self.edit(last, Some(json!({"name": "LAST", "value": "z"})), true)?;
        for _ in 0..64 {
            self.check()?;
            if self.quiet() {
                break;
            }
            self.read();
            self.write(true, false)?;
            self.push();
        }
        prop_assert!(self.quiet() && self.sent && !self.failed, "still saving");
        prop_assert!(self.typed.is_empty(), "{:?}", self.typed);
        Ok(())
    }
}

fn by_name(held: &[Json]) -> BTreeMap<String, Option<Json>> {
    held.iter()
        .map(|v| (v["name"].as_str().unwrap().to_owned(), Some(v.clone())))
        .collect()
}

fn settings(held: &[Json]) -> Json {
    let environment: Vec<Json> = held.iter().map(told).collect();
    json!({"providerInstances": {CODEX: {"driver": CODEX, "environment": environment}}})
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(96))]

    /// However edits, saves, answers, pushes and another client's changes
    /// interleave: what another client saved stays unless the user edited or
    /// removed the row of that name; a stored secret never goes to another
    /// name or into plain text, and is never saved as empty; a row being typed
    /// in stays as typed; no name is saved twice; and once every save is answered and every row
    /// complete, the rows are the environment's.
    #[test]
    fn variables_merge_with_another_clients(
        steps in proptest::collection::vec(step(), 1..40)
    ) {
        let mut model = Model::new();
        for step in &steps {
            match step {
                Step::TheySet(name, secret) => {
                    let value = model.value();
                    model.they(NAMES[*name], Some(variable(NAMES[*name], &value, *secret)));
                }
                Step::TheyRemove(name) => model.they(NAMES[*name], None),
                Step::TheyRenew(name) => {
                    model.they(NAMES[*name], None);
                    while !model.pushes.is_empty() {
                        model.push();
                    }
                    let value = model.value();
                    model.they(NAMES[*name], Some(variable(NAMES[*name], &value, true)));
                }
                Step::Read => model.read(),
                Step::Write(accepted, first) => model.write(*accepted, *first)?,
                Step::Push => model.push(),
                step => model.user(step)?,
            }
            model.check()?;
        }
        model.finish()?;
    }
}
