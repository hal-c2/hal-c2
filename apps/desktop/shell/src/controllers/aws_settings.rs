//! `awsSettings`: Settings → Integrations → AWS, beside Slack. The AWS
//! connections of the settings scope's first environment (HalC2.Aws on the
//! MC serving it), followed through the MC's `aws` shape while the
//! Integrations page shows. Like Slack, connections change one environment
//! at a time: with several selected the section shows the first and says
//! so. Access keys go to the MC in `integrations.aws.saveKeys` and never
//! come back; the page learns only `keysSet`.
//!
//! Publishes `awsSettings`: {open, loaded, failed (the MC could not follow
//! AWS; `error` says why), editable, statusNote ("" unless several
//! environments are selected), connections (the MC's, each with `usedBy`:
//! the names of the connections taking on a role with it), profiles,
//! signIn (null, or the SSO sign-in under way), error ("" or why the last
//! change or loading failed), pending (save | remove | saveKeys |
//! forgetKeys | verify | signIn, "" when idle), pendingId (the connection
//! the pending call is about)}.
//!
//! Actions (`awsSettings.`): `save {connection, accessKeyId?,
//! secretAccessKey?, sessionToken?}` (adds or changes a connection; keys
//! given with it are saved to the connection once it is), `remove {id}`,
//! `saveKeys {id, accessKeyId, secretAccessKey, sessionToken?}`,
//! `forgetKeys {id}`, `verify {id}` (who it signs in as; the MC keeps the
//! answer, or why not, on the connection), `signIn {id}` (an SSO profile's
//! device code), `copyCode` (the device code onto the clipboard), `retry`
//! (follows AWS again after it failed to load).

use std::rc::Rc;

use ljos::prelude::Engine;
use serde_json::json;

use crate::bridge::Bridge;
use crate::controller::{self, Controller, Init, Me};
use crate::controllers::navigation::SETTINGS_ROUTE;
use crate::controllers::settings::Map;
use crate::controllers::settings_scope::SettingsScope;
use crate::controllers::toasts::{DEFAULT_TIMEOUT_MS, Toasts};
use crate::json::Json;
use crate::mc::{Frame, Mc, McError, SubId};
use crate::settings_page;
use crate::store;

const KEY: &str = "awsSettings";
const SECTION: &str = "/settings/integrations";
const CONNECTION_FIELDS: [&str; 8] = [
    "id",
    "name",
    "type",
    "profile",
    "region",
    "roleArn",
    "externalId",
    "source",
];

/// An access key as the user typed it, sent once and then dropped.
struct Keys {
    access_key_id: String,
    secret_access_key: String,
    session_token: String,
}

impl Keys {
    /// The keys in `payload`: none when both are blank, an error when only
    /// one is given.
    fn of(payload: &Json) -> Result<Option<Keys>, String> {
        let field = |key: &str| settings_page::text(payload, key).trim().to_owned();
        let keys = Keys {
            access_key_id: field("accessKeyId"),
            secret_access_key: field("secretAccessKey"),
            session_token: field("sessionToken"),
        };
        match (
            keys.access_key_id.is_empty(),
            keys.secret_access_key.is_empty(),
        ) {
            (true, true) => Ok(None),
            (false, false) => Ok(Some(keys)),
            _ => Err("Enter both the access key ID and the secret access key.".into()),
        }
    }

    fn input(&self, id: &str) -> Json {
        let mut input = json!({
            "id": id,
            "accessKeyId": self.access_key_id,
            "secretAccessKey": self.secret_access_key,
        });
        if !self.session_token.is_empty() {
            input["sessionToken"] = json!(self.session_token);
        }
        input
    }
}

pub struct AwsSettings {
    bridge: Bridge,
    me: Me<AwsSettings>,
    mc: Rc<dyn Mc>,
    active: bool,
    open: bool,
    environment_id: String,
    subscription: Option<SubId>,
    /// Bumped when AWS is followed afresh or fails to load, so older answers
    /// are dropped.
    generation: u64,
    status: Map,
    /// Counts the statuses taken, so a call's answer can tell whether one
    /// came since it was made.
    statuses: u64,
    loaded: bool,
    failed: bool,
    error: String,
    pending: String,
    pending_id: String,
}

impl Controller for AwsSettings {
    fn new(init: Init<'_, Self>) -> Self {
        AwsSettings {
            bridge: init.bridge,
            me: init.me,
            mc: init.mc,
            active: false,
            open: false,
            environment_id: String::new(),
            subscription: None,
            generation: 0,
            status: Map::new(),
            statuses: 0,
            loaded: false,
            failed: false,
            error: String::new(),
            pending: String::new(),
            pending_id: String::new(),
        }
    }

    fn activate(&mut self, engine: &Engine) {
        if self.active {
            return;
        }
        self.active = true;
        let me = self.me.clone();
        self.bridge
            .watch(engine, SETTINGS_ROUTE, move |engine, route| {
                let open = settings_page::shows(route, &[SECTION]);
                me.run(engine, |c, engine| c.route(engine, open));
            });
        let me = self.me.clone();
        SettingsScope::of(engine).on_changed(move |engine| {
            me.run(engine, |c, engine| c.follow(engine));
        });
        // A window restored on Integrations has its route before this
        // activates.
        let route = self
            .bridge
            .published(engine, SETTINGS_ROUTE)
            .unwrap_or(Json::Null);
        self.route(engine, settings_page::shows(&route, &[SECTION]));
        self.publish(engine);
    }

    fn handle(&mut self, engine: &Engine, action: &str, payload: &Json) -> bool {
        let Some(name) = action
            .strip_prefix(KEY)
            .and_then(|rest| rest.strip_prefix('.'))
            .filter(|_| self.active)
        else {
            return false;
        };
        if !self.open || self.environment_id.is_empty() {
            return true;
        }
        if name == "copyCode" {
            self.copy_code(engine);
            return true;
        }
        if !self.pending.is_empty() {
            return true;
        }
        if name == "retry" {
            if self.failed {
                self.subscribe(engine);
                self.publish(engine);
            }
            return true;
        }
        // Until AWS is followed, a call's answer would be a status nothing
        // keeps current.
        if !self.loaded || !self.editable(engine) {
            return true;
        }
        let id = settings_page::text(payload, "id").trim().to_owned();
        match name {
            "save" => self.save(engine, payload),
            "saveKeys" => match Keys::of(payload) {
                _ if id.is_empty() => {}
                Ok(Some(keys)) => self.call(engine, "saveKeys", &id, keys.input(&id), None),
                Ok(None) => {
                    self.error = "Enter both the access key ID and the secret access key.".into();
                    self.publish(engine);
                }
                Err(why) => {
                    self.error = why;
                    self.publish(engine);
                }
            },
            "remove" | "forgetKeys" | "verify" | "signIn" if !id.is_empty() => {
                self.call(engine, name, &id, json!({"id": id}), None);
            }
            _ => {}
        }
        true
    }
}

impl AwsSettings {
    /// The environment whose connections show: the scope's first connected
    /// one.
    fn inspected(&self, engine: &Engine) -> String {
        if !self.open {
            return String::new();
        }
        SettingsScope::of(engine)
            .targets()
            .into_iter()
            .next()
            .unwrap_or_default()
    }

    fn route(&mut self, engine: &Engine, open: bool) {
        if open == self.open {
            return;
        }
        self.open = open;
        self.follow(engine);
    }

    fn editable(&self, engine: &Engine) -> bool {
        let scope = SettingsScope::of(engine);
        !scope.project_scope() && scope.editable(engine) && scope.targets().len() == 1
    }

    fn follow(&mut self, engine: &Engine) {
        let environment_id = self.inspected(engine);
        if environment_id != self.environment_id {
            self.environment_id = environment_id;
            self.subscribe(engine);
        }
        self.publish(engine);
    }

    /// Follows the inspected environment's AWS afresh, from loading. Frames
    /// of the old subscription stop with it.
    fn subscribe(&mut self, engine: &Engine) {
        if let Some(old) = self.subscription.take() {
            self.mc.unsubscribe(old);
        }
        self.reset();
        if self.environment_id.is_empty() {
            return;
        }
        let mc = store::with(engine, |s| s.mc_serving(&self.environment_id));
        let me = self.me.clone();
        self.subscription = Some(self.mc.subscribe(
            json!({"type": "aws", "mc": mc}),
            Box::new(move |engine: &Engine, frame: &Frame| {
                let status = frame
                    .get("status")
                    .and_then(Json::as_object)
                    .cloned()
                    .unwrap_or_default();
                let reason = frame
                    .get("reason")
                    .and_then(Json::as_str)
                    .unwrap_or_default()
                    .to_owned();
                match frame.get("t").and_then(Json::as_str).unwrap_or_default() {
                    "aws" => me.run(engine, |c, engine| c.take(engine, status)),
                    "error" => me.run(engine, |c, engine| c.fail(engine, &reason)),
                    _ => {}
                }
            }),
            None,
        ));
    }

    /// Forgets what was shown. A call in flight answers for that: the
    /// buttons are free again.
    fn reset(&mut self) {
        self.status = Map::new();
        self.loaded = false;
        self.failed = false;
        self.error.clear();
        self.pending.clear();
        self.pending_id.clear();
        self.generation += 1;
    }

    /// The MC could not follow AWS and watches nothing for it: the page says
    /// why until the user retries.
    fn fail(&mut self, engine: &Engine, reason: &str) {
        if let Some(old) = self.subscription.take() {
            self.mc.unsubscribe(old);
        }
        self.reset();
        self.failed = true;
        self.error = reason.to_owned();
        self.publish(engine);
    }

    /// A status from the MC is newer than the page's own error, so it
    /// replaces it; each connection carries its own.
    fn take(&mut self, engine: &Engine, status: Map) {
        self.statuses += 1;
        self.status = status;
        self.loaded = true;
        self.error.clear();
        self.publish(engine);
    }

    /// `save`: the connection as the form gives it, blank fields left out;
    /// keys given with it follow once the MC has named it.
    fn save(&mut self, engine: &Engine, payload: &Json) {
        let given = payload.get("connection").cloned().unwrap_or(Json::Null);
        let mut connection = Map::new();
        for field in CONNECTION_FIELDS {
            let value = settings_page::text(&given, field).trim();
            if !value.is_empty() {
                connection.insert(field.to_owned(), json!(value));
            }
        }
        if !connection.contains_key("name") {
            self.error = "Give the connection a name.".into();
            self.publish(engine);
            return;
        }
        let keys = match Keys::of(payload) {
            Ok(keys) => keys.filter(|_| connection.get("type") == Some(&json!("keys"))),
            Err(why) => {
                self.error = why;
                self.publish(engine);
                return;
            }
        };
        let id = settings_page::text(&given, "id").trim().to_owned();
        self.call(
            engine,
            "save",
            &id,
            json!({"connection": Json::Object(connection)}),
            keys,
        );
    }

    /// `integrations.aws.<method>` on the inspected environment. The MC
    /// answers and pushes its status along different paths, so a status
    /// that arrived while the call was out may be newer than the answer,
    /// which then only frees the buttons. `keys` follow a save of a keys
    /// connection, to the id the MC gave it.
    fn call(&mut self, engine: &Engine, method: &str, id: &str, input: Json, keys: Option<Keys>) {
        self.pending = method.to_owned();
        self.pending_id = id.to_owned();
        self.error.clear();
        let me = self.me.clone();
        let generation = self.generation;
        let statuses = self.statuses;
        let method = method.to_owned();
        self.mc.call(
            &self.environment_id,
            &format!("integrations.aws.{method}"),
            input,
            Box::new(move |engine: &Engine, result: Result<Json, McError>| {
                me.run(engine, |c, engine| {
                    if c.generation != generation {
                        return;
                    }
                    c.answered(engine, &method, statuses, result, keys);
                });
            }),
        );
        self.publish(engine);
    }

    fn answered(
        &mut self,
        engine: &Engine,
        method: &str,
        statuses: u64,
        result: Result<Json, McError>,
        keys: Option<Keys>,
    ) {
        self.pending.clear();
        self.pending_id.clear();
        let current = self.statuses == statuses;
        match result {
            // A connection that cannot sign in says why on itself: the MC
            // keeps the reason there and pushes it.
            Err(_) if method == "verify" => {}
            Err(e) => self.error = e.message,
            Ok(answer) => match method {
                "verify" => {}
                "signIn" => {
                    if current {
                        self.status.insert("signIn".into(), answer);
                    }
                }
                "save" => {
                    if current && let Some(status) = answer.get("status").and_then(Json::as_object)
                    {
                        self.take(engine, status.clone());
                    }
                    let id = settings_page::text(&answer, "id").to_owned();
                    if let Some(keys) = keys.filter(|_| !id.is_empty()) {
                        let input = keys.input(&id);
                        self.call(engine, "saveKeys", &id, input, None);
                        return;
                    }
                }
                _ => {
                    if current && let Some(status) = answer.as_object() {
                        self.take(engine, status.clone());
                    }
                }
            },
        }
        self.publish(engine);
    }

    /// The SSO sign-in's device code onto the clipboard.
    fn copy_code(&mut self, engine: &Engine) {
        let code = self
            .status
            .get("signIn")
            .map(|s| settings_page::text(s, "code").to_owned())
            .unwrap_or_default();
        if code.is_empty() {
            return;
        }
        let copied = self.bridge.copy_to_clipboard(engine, &code);
        controller::with::<Toasts, _>(engine, |toasts, engine| {
            if copied {
                toasts.show(
                    engine,
                    "success",
                    "Device code copied",
                    "Confirm it on the page AWS opened.",
                    None,
                    DEFAULT_TIMEOUT_MS,
                );
            } else {
                toasts.error(engine, "Could not copy the device code", "");
            }
        });
    }

    /// The MC's connections, each with the names of those taking on a role
    /// with it (it cannot be removed while they do).
    fn connections(&self) -> Vec<Json> {
        let connections = self
            .status
            .get("connections")
            .and_then(Json::as_array)
            .cloned()
            .unwrap_or_default();
        connections
            .iter()
            .map(|connection| {
                let id = settings_page::text(connection, "id");
                let used_by: Vec<&str> = connections
                    .iter()
                    .filter(|other| {
                        settings_page::text(other, "type") == "assumeRole"
                            && settings_page::text(other, "source") == id
                    })
                    .map(|other| settings_page::text(other, "name"))
                    .collect();
                let mut connection = connection.clone();
                if let Some(c) = connection.as_object_mut() {
                    c.insert("usedBy".into(), json!(used_by));
                }
                connection
            })
            .collect()
    }

    fn publish(&self, engine: &Engine) {
        if !self.active {
            return;
        }
        if !self.open {
            self.bridge.publish(engine, KEY, json!({"open": false}));
            return;
        }
        let scope = SettingsScope::of(engine);
        let targets = scope.targets();
        let sign_in = self
            .status
            .get("signIn")
            .filter(|s| s.is_object())
            .cloned()
            .unwrap_or(Json::Null);
        self.bridge.publish(
            engine,
            KEY,
            json!({
                "open": true,
                "loaded": self.loaded,
                "failed": self.failed,
                "editable": self.loaded && self.editable(engine),
                "statusNote": if targets.len() > 1 {
                    format!(
                        "AWS for {}. Select one environment to change its connections.",
                        scope.label(engine, &self.environment_id)
                    )
                } else {
                    String::new()
                },
                "connections": self.connections(),
                "profiles": self.status.get("profiles").cloned().unwrap_or_else(|| json!([])),
                "signIn": sign_in,
                "error": self.error,
                "pending": self.pending,
                "pendingId": self.pending_id,
            }),
        );
    }
}
