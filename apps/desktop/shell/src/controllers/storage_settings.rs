//! `storageSettings`, desktop-qt's StorageSettingsController: Settings →
//! Storage, the cleanup rules the MC sweeps by (HalC2.StorageCleanup),
//! across the settings scope. At a project scope only the worktree rules
//! show, as the project's `worktreeCleanup` override: inherited, off, or its
//! own rules.
//!
//! Publishes `storageSettings`: {status: ready | loading | unsupported,
//! notice (why nothing shows), eligible [{id, label}] (environments that can
//! show it), projectScope, mode: {value: inherit | off | custom, mixed},
//! worktrees and artifacts: [{key, title, description, days (a retention in
//! days rather than a switch), value (bool, or days and null for off),
//! mixed}] (worktrees empty while a project inherits or is off)}.
//!
//! keepWhen: {value: any-local-files | uncommitted-changes |
//! tracked-changes, mixed} (what local changes keep a worktree), and at
//! machine scope worktreesDirectory and temporaryFilesFolder: {value,
//! mixed} (empty for the default) and lastRun (Delete
//! now's results): {running, machines: [{id, label, error, bytesRecovered,
//! entries: [the MC's report rows, each with its machine and a size text]}]}.
//!
//! Actions: `storageSettings.set {key, value}` (a days rule takes a number
//! of days, or null to turn it off), `storageSettings.mode {mode}`,
//! `storageSettings.keepWhen {choice}`,
//! `storageSettings.worktreesDirectory {folder}`,
//! `storageSettings.temporaryFilesFolder {folder}`, `storageSettings.deleteNow`.
//!
//! An age is saved only once the user settles on it (upstream #22208):
//! `storageSettings.draft {key, value}` shows an age without saving it
//! (`{key, on: true}`, a rule switched on, drafts 8 days; null drops the draft, a value that is
//! not a number keeps the draft or saved age), and
//! `storageSettings.commit {key}` saves the draft, when there is one. A row
//! with a draft shows it as its value with `draft: true`.

use std::collections::BTreeMap;
use std::rc::Rc;

use ljos::prelude::Engine;
use serde_json::json;

use crate::bridge::Bridge;
use crate::controller::{Controller, Init, Me};
use crate::controllers::settings::Map;
use crate::controllers::settings_scope::SettingsScope;
use crate::json::Json;
use crate::mc::Mc;
use crate::settings_page;

const KEY: &str = "storageSettings";
const POLICY: &str = "worktreeCleanup";
const STORAGE: &str = "storageCleanup";
const KEEP_WHEN: &str = "worktreeKeepWhen";
/// What local changes keep a worktree; the first is the default, and the
/// one a value this client does not know reads as (the MC keeps the most
/// for it too).
const KEEP_CHOICES: [&str; 3] = ["any-local-files", "uncommitted-changes", "tracked-changes"];
/// The age a retention rule switched on starts at.
pub const DEFAULT_DAYS: i64 = 8;

struct Rule {
    key: &'static str,
    title: &'static str,
    description: &'static str,
    /// A retention in days rather than a switch.
    days: bool,
    worktree: bool,
    /// The days a rule that was never set reads as; none when it starts off.
    unset: Option<i64>,
    /// The fewest days it keeps (at most ten years).
    min: i64,
}

const RULES: [Rule; 8] = [
    Rule {
        key: "worktreeOnDelete",
        title: "Delete worktrees with deleted threads",
        description: "Remove unused worktrees when active or archived threads are deleted. Worktrees with local changes are kept.",
        days: false,
        worktree: true,
        unset: None,
        min: 1,
    },
    Rule {
        key: "worktreeAfterDays",
        title: "Delete inactive worktrees",
        description: "Remove worktrees after their threads have been inactive for this many days. Branches and thread history are kept.",
        days: true,
        worktree: true,
        unset: None,
        min: 1,
    },
    Rule {
        key: "worktreeSettledAfterDays",
        title: "Delete worktrees of settled threads",
        description: "Remove a thread's worktree this many days after the thread settles; 0 removes it once it settles. Branches and thread history are kept.",
        days: true,
        worktree: true,
        unset: None,
        min: 0,
    },
    Rule {
        key: "worktreeOnMerge",
        title: "Delete merged worktrees",
        description: "Remove worktrees whose pull request is merged and whose commits are included in the default branch.",
        days: false,
        worktree: true,
        unset: None,
        min: 1,
    },
    Rule {
        key: "worktreeUnchanged",
        title: "Delete unchanged worktrees",
        description: "Remove worktrees with no commits beyond the default branch.",
        days: false,
        worktree: true,
        unset: None,
        min: 1,
    },
    Rule {
        key: "browserArtifactsAfterDays",
        title: "Delete old browser artifacts",
        description: "Delete saved browser captures after this many days. Older capture links will no longer open.",
        days: true,
        worktree: false,
        unset: None,
        min: 1,
    },
    Rule {
        key: "logsAfterDays",
        title: "Delete old rotated logs",
        description: "Delete inactive rotated log files after this many days. Current logs are kept.",
        days: true,
        worktree: false,
        unset: None,
        min: 1,
    },
    Rule {
        key: "threadTempAfterDays",
        title: "Delete idle threads' temporary files",
        description: "Delete a thread's temporary files after it has been idle for this many days. They always go with the thread.",
        days: true,
        worktree: false,
        unset: Some(7),
        min: 1,
    },
];

fn find(key: &str) -> Option<&'static Rule> {
    RULES.iter().find(|r| r.key == key)
}

fn object(settings: &Map, key: &str) -> Map {
    settings
        .get(key)
        .and_then(Json::as_object)
        .cloned()
        .unwrap_or_default()
}

/// The project's `worktreeCleanup` mode: inherit, off or custom.
fn mode(settings: &Map, project_id: &str) -> &'static str {
    let policy = SettingsScope::override_of(settings, project_id, POLICY);
    match policy
        .as_ref()
        .and_then(|p| p.get("mode"))
        .and_then(Json::as_str)
    {
        Some("off") => "off",
        Some("custom") => "custom",
        _ => "inherit",
    }
}

/// resolveWorktreeCleanup: the rules a project (or, with none, the
/// environment) sweeps worktrees by, each with its default.
fn worktree_rules(settings: &Map, project_id: &str) -> Map {
    let mut policy = object(settings, POLICY);
    if !project_id.is_empty() && mode(settings, project_id) != "inherit" {
        policy = SettingsScope::override_of(settings, project_id, POLICY)
            .and_then(|p| p.as_object().cloned())
            .unwrap_or_default();
    }
    let source = match policy.get("mode").and_then(Json::as_str) {
        Some("custom") => object(&policy, "rules"),
        Some("off") => Map::new(),
        _ => object(settings, STORAGE),
    };
    let keep = source
        .get(KEEP_WHEN)
        .and_then(Json::as_str)
        .filter(|c| KEEP_CHOICES.contains(c))
        .unwrap_or(KEEP_CHOICES[0]);
    std::iter::once((KEEP_WHEN.to_owned(), json!(keep)))
        .chain(RULES.iter().filter(|r| r.worktree).map(|r| {
            let value = source.get(r.key);
            let value = if r.days {
                value
                    .filter(|v| v.is_number())
                    .cloned()
                    .unwrap_or(Json::Null)
            } else {
                Json::Bool(value.and_then(Json::as_bool).unwrap_or(false))
            };
            (r.key.to_owned(), value)
        }))
        .collect()
}

/// `bytes` for people: "512 B", "1.5 MB".
fn size(bytes: u64) -> String {
    const UNITS: [&str; 5] = ["B", "KB", "MB", "GB", "TB"];
    let mut value = bytes as f64;
    let mut unit = 0;
    while value >= 1024.0 && unit < UNITS.len() - 1 {
        value /= 1024.0;
        unit += 1;
    }
    if unit == 0 {
        format!("{bytes} B")
    } else {
        format!("{value:.1} {}", UNITS[unit])
    }
}

/// `value` as a rule's days, kept between its least and ten years; none
/// when it is not a number.
fn days_of(rule: &Rule, value: Option<&Json>) -> Option<i64> {
    let days = value?.as_f64()?.round() as i64;
    Some(days.clamp(rule.min, 3650))
}

pub struct StorageSettings {
    bridge: Bridge,
    me: Me<StorageSettings>,
    mc: Rc<dyn Mc>,
    active: bool,
    /// Ages shown but not saved yet, by rule.
    drafts: BTreeMap<String, i64>,
    /// Delete now's results, once it was chosen.
    last_run: Option<Json>,
}

impl Controller for StorageSettings {
    fn new(init: Init<'_, Self>) -> Self {
        StorageSettings {
            bridge: init.bridge,
            me: init.me,
            mc: init.mc,
            active: false,
            drafts: BTreeMap::new(),
            last_run: None,
        }
    }

    fn activate(&mut self, engine: &Engine) {
        if self.active {
            return;
        }
        self.active = true;
        let me = self.me.clone();
        SettingsScope::of(engine).on_changed(move |engine| {
            me.run(engine, |c, engine| c.publish(engine));
        });
        self.publish(engine);
    }

    fn handle(&mut self, engine: &Engine, action: &str, payload: &Json) -> bool {
        if !self.active || !action.starts_with("storageSettings.") {
            return false;
        }
        let scope = SettingsScope::of(engine);
        match action {
            "storageSettings.set" => {
                let key = settings_page::text(payload, "key").to_owned();
                let Some(rule) = find(&key) else {
                    return true;
                };
                let value = payload.get("value");
                let value = if rule.days {
                    days_of(rule, value).map_or(Json::Null, |d| json!(d))
                } else {
                    Json::Bool(settings_page::flag(value))
                };
                self.drafts.remove(&key);
                self.save(engine, &key, value);
                self.publish(engine);
            }
            "storageSettings.keepWhen" => {
                let choice = settings_page::text(payload, "choice");
                if KEEP_CHOICES.contains(&choice) {
                    self.save(engine, KEEP_WHEN, json!(choice));
                }
            }
            "storageSettings.draft" => {
                let key = settings_page::text(payload, "key").to_owned();
                let Some(rule) = find(&key).filter(|r| r.days) else {
                    return true;
                };
                match payload.get("value") {
                    _ if payload["on"] == json!(true) => {
                        self.drafts.insert(key, DEFAULT_DAYS);
                    }
                    None | Some(Json::Null) => {
                        self.drafts.remove(&key);
                    }
                    value => {
                        if let Some(days) = days_of(rule, value) {
                            self.drafts.insert(key, days);
                        }
                    }
                }
                self.publish(engine);
            }
            "storageSettings.commit" => {
                let key = settings_page::text(payload, "key");
                if let Some(days) = self.drafts.remove(key) {
                    self.save(engine, key, json!(days));
                    self.publish(engine);
                }
            }
            "storageSettings.deleteNow" => self.delete_now(engine),
            // Where new worktrees go, per machine (upstream #16231); the MC
            // remembers the folder it replaces so worktrees left there stay its own.
            "storageSettings.worktreesDirectory" => {
                let folder = settings_page::text(payload, "folder").trim().to_owned();
                if scope.project_scope() {
                    return true;
                }
                scope.write(
                    engine,
                    move |mut settings, _| {
                        settings.insert("worktreesDirectory".into(), json!(folder.clone()));
                        settings
                    },
                    "",
                );
            }
            "storageSettings.temporaryFilesFolder" => {
                let folder = settings_page::text(payload, "folder").trim().to_owned();
                if scope.project_scope() {
                    return true;
                }
                scope.write(
                    engine,
                    move |mut settings, _| {
                        let mut storage = object(&settings, STORAGE);
                        storage.insert("temporaryFilesFolder".into(), json!(folder.clone()));
                        settings.insert(STORAGE.into(), Json::Object(storage));
                        settings
                    },
                    "",
                );
            }
            "storageSettings.mode" => {
                let mode = settings_page::text(payload, "mode").to_owned();
                if !scope.project_scope() {
                    return true;
                }
                scope.write(
                    engine,
                    move |settings, project_id| {
                        let value = match mode.as_str() {
                            "off" => Some(json!({"mode": "off"})),
                            // Custom rules start with none turned on, as upstream's.
                            "custom" => Some(json!({
                                "mode": "custom",
                                "rules": worktree_rules(&Map::new(), ""),
                            })),
                            _ => None,
                        };
                        SettingsScope::with_override(settings, project_id, POLICY, value)
                    },
                    "",
                );
            }
            _ => {}
        }
        true
    }
}

impl StorageSettings {
    /// Saves `key` on every target: at a project scope into its own rules
    /// (worktree rules only), otherwise into the machine's.
    fn save(&self, engine: &Engine, key: &str, value: Json) {
        let scope = SettingsScope::of(engine);
        let key = key.to_owned();
        if scope.project_scope() {
            if !(key == KEEP_WHEN || find(&key).is_some_and(|r| r.worktree)) {
                return;
            }
            scope.write(
                engine,
                move |settings, project_id| {
                    let mut rules = worktree_rules(&settings, project_id);
                    rules.insert(key.clone(), value.clone());
                    SettingsScope::with_override(
                        settings,
                        project_id,
                        POLICY,
                        Some(json!({"mode": "custom", "rules": rules})),
                    )
                },
                "",
            );
        } else {
            scope.write(
                engine,
                move |mut settings, _| {
                    let mut storage = object(&settings, STORAGE);
                    storage.insert(key.clone(), value.clone());
                    settings.insert(STORAGE.into(), Json::Object(storage));
                    settings
                },
                "",
            );
        }
    }

    /// Delete now: each target machine runs its cleanup rules once
    /// (`hal-c2.deleteStorageNow`, which waits for a sweep under way rather
    /// than running beside it) and its report becomes the last run.
    fn delete_now(&mut self, engine: &Engine) {
        let scope = SettingsScope::of(engine);
        let running = self
            .last_run
            .as_ref()
            .is_some_and(|run| run["running"] == json!(true));
        if running || scope.project_scope() || !scope.editable(engine) {
            return;
        }
        let targets = scope.targets();
        let machines: Vec<Json> = targets
            .iter()
            .map(|id| json!({"id": id, "label": scope.label(engine, id), "entries": [], "bytesRecovered": 0, "recovered": "", "error": Json::Null, "done": false}))
            .collect();
        self.last_run = Some(json!({"running": true, "machines": machines}));
        self.publish(engine);
        for id in targets {
            let me = self.me.clone();
            let environment = id.clone();
            self.mc.call(
                &id,
                "hal-c2.deleteStorageNow",
                json!({}),
                Box::new(move |engine, result| {
                    me.run(engine, move |c, engine| c.ran(engine, &environment, result));
                }),
            );
        }
    }

    fn ran(
        &mut self,
        engine: &Engine,
        environment: &str,
        result: Result<Json, crate::mc::McError>,
    ) {
        let Some(run) = self.last_run.as_mut() else {
            return;
        };
        let Some(machines) = run["machines"].as_array_mut() else {
            return;
        };
        for machine in machines.iter_mut() {
            if machine["id"] != environment || machine["done"] == json!(true) {
                continue;
            }
            machine["done"] = json!(true);
            match &result {
                Ok(answer) => {
                    // Each result names its machine (upstream #20211); an MC
                    // older than that gets the label the scope knows it by.
                    let label = machine["label"].clone();
                    let entries = answer
                        .get("entries")
                        .and_then(Json::as_array)
                        .map(|entries| {
                            entries
                                .iter()
                                .map(|entry| {
                                    let mut entry = entry.clone();
                                    if !entry["machine"].is_string() {
                                        entry["machine"] = label.clone();
                                    }
                                    let bytes = entry["bytes"].as_u64().unwrap_or(0);
                                    entry["size"] = if bytes > 0 {
                                        json!(size(bytes))
                                    } else {
                                        json!("")
                                    };
                                    entry
                                })
                                .collect::<Vec<_>>()
                        })
                        .unwrap_or_default();
                    machine["entries"] = json!(entries);
                    let bytes = answer
                        .get("bytesRecovered")
                        .and_then(Json::as_u64)
                        .unwrap_or(0);
                    machine["bytesRecovered"] = json!(bytes);
                    machine["recovered"] = json!(size(bytes));
                }
                Err(error) => machine["error"] = json!(error.message),
            }
        }
        let done = machines.iter().all(|m| m["done"] == json!(true));
        run["running"] = json!(!done);
        self.publish(engine);
    }

    fn publish(&self, engine: &Engine) {
        if !self.active {
            return;
        }
        let scope = SettingsScope::of(engine);
        let project = scope.project_scope();
        let lacking = scope.lacking(if project {
            "projectWorktreeCleanup"
        } else {
            "storageCleanup"
        });
        let reading = scope.read(|settings, _| Some(Json::Object(settings.clone())));
        let (status, notice, eligible) = if !lacking.is_empty() {
            let eligible: Vec<Json> = if project {
                Vec::new()
            } else {
                scope
                    .targets()
                    .into_iter()
                    .filter(|id| !lacking.contains(id))
                    .map(|id| json!({"label": scope.label(engine, &id), "id": id}))
                    .collect()
            };
            let notice = if project {
                "Update the selected machines to configure project worktree cleanup."
            } else {
                "Update the selected environments to use storage cleanup, or choose a machine that supports it."
            };
            ("unsupported", Some(notice), Some(eligible))
        } else if reading.known == 0 {
            ("loading", None, None)
        } else {
            ("ready", None, None)
        };
        let mode_reading =
            scope.read(|settings, project_id| Some(json!(mode(settings, project_id))));
        let mode_value = mode_reading
            .value
            .as_ref()
            .and_then(Json::as_str)
            .unwrap_or("inherit")
            .to_owned();
        let show_worktrees = !project || (!mode_reading.mixed && mode_value == "custom");
        let mut worktrees = Vec::new();
        let mut artifacts = Vec::new();
        for rule in &RULES {
            if if rule.worktree {
                !show_worktrees
            } else {
                project
            } {
                continue;
            }
            let key = rule.key;
            let value = scope.read(move |settings, project_id| {
                if find(key).is_some_and(|r| r.worktree) {
                    return worktree_rules(settings, project_id).get(key).cloned();
                }
                Some(match object(settings, STORAGE).get(key) {
                    None => find(key)
                        .and_then(|r| r.unset)
                        .map_or(Json::Null, |d| json!(d)),
                    Some(v) if v.is_number() => v.clone(),
                    Some(_) => Json::Null,
                })
            });
            let draft = self.drafts.get(key).copied();
            let row = json!({
                "key": rule.key,
                "title": rule.title,
                "description": rule.description,
                "days": rule.days,
                "min": rule.min,
                "value": draft.map_or(value.value.unwrap_or(Json::Null), |d| json!(d)),
                "draft": draft.is_some(),
                "mixed": value.mixed && draft.is_none(),
            });
            if rule.worktree {
                worktrees.push(row);
            } else {
                artifacts.push(row);
            }
        }
        let mut state = Map::new();
        state.insert("projectScope".into(), json!(project));
        state.insert("status".into(), json!(status));
        if let Some(notice) = notice {
            state.insert("notice".into(), json!(notice));
        }
        if let Some(eligible) = eligible {
            state.insert("eligible".into(), json!(eligible));
        }
        state.insert(
            "mode".into(),
            json!({"value": mode_value, "mixed": mode_reading.mixed}),
        );
        state.insert("worktrees".into(), json!(worktrees));
        if show_worktrees {
            let keep = scope.read(|settings, project_id| {
                worktree_rules(settings, project_id).get(KEEP_WHEN).cloned()
            });
            state.insert(
                "keepWhen".into(),
                json!({"value": keep.value.unwrap_or(json!(KEEP_CHOICES[0])), "mixed": keep.mixed}),
            );
        }
        state.insert("artifacts".into(), json!(artifacts));
        if !project {
            let location = scope.read(|settings, _| {
                Some(json!(
                    settings
                        .get("worktreesDirectory")
                        .and_then(Json::as_str)
                        .unwrap_or_default()
                ))
            });
            state.insert(
                "worktreesDirectory".into(),
                json!({"value": location.value.and_then(|v| v.as_str().map(str::to_owned)).unwrap_or_default(),
                       "mixed": location.mixed}),
            );
            let folder = scope.read(|settings, _| {
                Some(json!(
                    object(settings, STORAGE)
                        .get("temporaryFilesFolder")
                        .and_then(Json::as_str)
                        .unwrap_or_default()
                ))
            });
            state.insert(
                "temporaryFilesFolder".into(),
                json!({"value": folder.value.and_then(|v| v.as_str().map(str::to_owned)).unwrap_or_default(),
                       "mixed": folder.mixed}),
            );
            if let Some(run) = &self.last_run {
                state.insert("lastRun".into(), run.clone());
            }
        }
        self.bridge.publish(engine, KEY, Json::Object(state));
    }
}
