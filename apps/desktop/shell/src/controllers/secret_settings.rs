//! `secretSettings`: Settings → Connections → Secrets, the secret providers
//! (vaults such as 1Password) that sensitive provider settings can read from
//! instead of holding a value (features/settings/connections.feature, Rule:
//! Secret providers). They are the settings document's `secretProviders`
//! (packages/contracts SecretProviderConfig), read and written through
//! [`EnvironmentSettings`] on the connected environment while the page is
//! open; the MC checks each before saving it (HalC2.SecretProviders).
//!
//! Publishes `secretSettings`: {supported (the environment reports
//! `secretProviderSettings`), open, ready, canManage, manageReason (string |
//! null), busy, error (string | null), kinds [{kind, label}] (what can be
//! added), providers: [{id, label, kind, kindLabel, account, revealed}]}. The
//! page shows an account once the user reveals it. `canManage` is false
//! while the session lists what it may do without `settings:write` and
//! `terminal:operate`; one that lists nothing leaves it to the MC.
//!
//! Actions: `secretSettings.add` {kind?, label, account}, `secretSettings.edit` {id,
//! label, account}, `secretSettings.remove` {id}, `secretSettings.reveal` {id}
//! (and again to hide it).

use std::collections::HashSet;
use std::rc::Rc;

use ljos::prelude::Engine;
use serde_json::json;

use crate::auth_session;
use crate::bridge::Bridge;
use crate::controller::{Controller, Init, Me};
use crate::controllers::navigation::SETTINGS_ROUTE;
use crate::environment_settings::{EnvironmentSettings, Outcome};
use crate::json::Json;
use crate::mc::Mc;
use crate::store;

pub const SECTION: &str = "/settings/secrets";
/// The environment capability that says it keeps secret providers.
pub const CAPABILITY: &str = "secretProviderSettings";
const ONE_PASSWORD: &str = "one_password";
const MANAGE_REASON: &str = "Adding, editing and removing secret providers needs a session that may change this environment's settings and use its terminal (settings:write, terminal:operate). Pair this device with a link that grants them.";

pub struct SecretSettings {
    bridge: Bridge,
    me: Me<SecretSettings>,
    mc: Rc<dyn Mc>,
    settings: EnvironmentSettings,
    active: bool,
    open: bool,
    /// What the session may do: None until it is read, or when it lists nothing.
    may_write: Option<bool>,
    session: Option<auth_session::Reader>,
    revealed: HashSet<String>,
    busy: bool,
    error: String,
}

/// The kinds this client can set up, as the MC names them.
pub fn kind_label(kind: &str) -> &str {
    match kind {
        ONE_PASSWORD => "1Password",
        other => other,
    }
}

/// Whether the session may change the secret providers, which the MC lets a
/// settings write do only with `settings:write` and `terminal:operate`
/// (HalC2.Rpc.required_scopes), as HalC2.Auth.Scopes reads a grant:
/// `permissions` is what it may do; `scopes` alone is a grant that, in the
/// legacy vocabulary only, holds `settings:write` through
/// `orchestration:operate`. None when the session lists neither.
pub fn may_manage_secrets(session: &Json) -> Option<bool> {
    let names = |key: &str| {
        session.get(key).and_then(Json::as_array).map(|list| {
            list.iter()
                .filter_map(Json::as_str)
                .map(str::to_owned)
                .collect::<Vec<_>>()
        })
    };
    let holds = |list: &[String], scope: &str| list.iter().any(|s| s == scope);
    if let Some(permissions) = names("permissions") {
        return Some(
            holds(&permissions, "settings:write") && holds(&permissions, "terminal:operate"),
        );
    }
    let scopes = names("scopes")?;
    const SPLIT: [&str; 9] = [
        "settings:write",
        "providers:manage",
        "environment:maintain",
        "source-control:write",
        "filesystem:read",
        "filesystem:write",
        "preview:operate",
        "diagnostics:read",
        "terminal:read",
    ];
    let exact = scopes.iter().any(|s| SPLIT.contains(&s.as_str()));
    let settings =
        holds(&scopes, "settings:write") || (!exact && holds(&scopes, "orchestration:operate"));
    Some(settings && holds(&scopes, "terminal:operate"))
}

/// A new provider's id from its label, as HalC2.SecretProviders takes one
/// (`^[a-zA-Z0-9][a-zA-Z0-9_-]*$`, at most 64): lower case, other characters
/// as `-`, and a number after it when `taken` has it.
pub fn provider_id(label: &str, taken: &dyn Fn(&str) -> bool) -> String {
    let slug: String = label
        .trim()
        .to_lowercase()
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '_' || c == '-' {
                c
            } else {
                '-'
            }
        })
        .collect();
    let slug = slug.trim_start_matches(['-', '_']);
    let base: String = if slug.is_empty() { "vault" } else { slug }
        .chars()
        .take(60)
        .collect();
    let mut id = base.clone();
    let mut n = 2;
    while taken(&id) {
        id = format!("{base}-{n}");
        n += 1;
    }
    id
}

fn opened(route: &Json) -> bool {
    route.get("kind").and_then(Json::as_str) == Some("settings")
        && route.get("section").and_then(Json::as_str) == Some(SECTION)
}

fn field<'a>(value: &'a Json, key: &str) -> &'a str {
    value.get(key).and_then(Json::as_str).unwrap_or("")
}

fn or_null(text: &str) -> Json {
    if text.is_empty() {
        Json::Null
    } else {
        json!(text)
    }
}

fn entry(label: &str, account: &str) -> Json {
    json!({"kind": ONE_PASSWORD, "label": label.trim(),
           "config": {"account": account.trim()}})
}

/// The document's providers, an empty object when it has none.
fn providers_of(settings: &Json) -> serde_json::Map<String, Json> {
    settings
        .get("secretProviders")
        .and_then(Json::as_object)
        .cloned()
        .unwrap_or_default()
}

fn with_providers(mut settings: Json, providers: serde_json::Map<String, Json>) -> Json {
    if let Some(object) = settings.as_object_mut() {
        object.insert("secretProviders".into(), Json::Object(providers));
    }
    settings
}

impl Controller for SecretSettings {
    fn new(init: Init<'_, Self>) -> Self {
        let settings = EnvironmentSettings::new(init.mc.clone());
        let me = init.me.clone();
        settings.on_changed(move |engine| me.run(engine, |s, engine| s.publish(engine)));
        SecretSettings {
            bridge: init.bridge,
            me: init.me,
            mc: init.mc,
            settings,
            active: false,
            open: false,
            may_write: None,
            session: None,
            revealed: HashSet::new(),
            busy: false,
            error: String::new(),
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
                let open = opened(route);
                me.run(engine, |s, engine| s.set_open(engine, open));
            });
        let open = self
            .bridge
            .published(engine, SETTINGS_ROUTE)
            .is_some_and(|r| opened(&r));
        self.set_open(engine, open);
        self.publish(engine);
    }

    fn handle(&mut self, engine: &Engine, action: &str, payload: &Json) -> bool {
        if !self.active {
            return false;
        }
        let id = field(payload, "id").to_owned();
        match action {
            "secretSettings.reveal" => {
                if !self.revealed.remove(&id) {
                    self.revealed.insert(id);
                }
                self.publish(engine);
            }
            "secretSettings.add" => {
                let (label, account) = (field(payload, "label"), field(payload, "account"));
                let kind = field(payload, "kind");
                // 1Password is the one kind this client sets up.
                if label.trim().is_empty()
                    || account.trim().is_empty()
                    || !(kind.is_empty() || kind == ONE_PASSWORD)
                {
                    return true;
                }
                let added = entry(label, account);
                self.change(engine, move |settings| {
                    let mut providers = providers_of(&settings);
                    let id = provider_id(field(&added, "label"), &|id| providers.contains_key(id));
                    providers.insert(id, added.clone());
                    Ok(with_providers(settings, providers))
                });
            }
            "secretSettings.edit" => {
                let (label, account) = (
                    field(payload, "label").to_owned(),
                    field(payload, "account").to_owned(),
                );
                if label.trim().is_empty() || account.trim().is_empty() {
                    return true;
                }
                self.change(engine, move |settings| {
                    let mut providers = providers_of(&settings);
                    let Some(current) = providers.get(&id) else {
                        return Err("That secret provider was removed meanwhile.".into());
                    };
                    let mut next = entry(&label, &account);
                    next["kind"] = current.get("kind").cloned().unwrap_or(json!(ONE_PASSWORD));
                    providers.insert(id.clone(), next);
                    Ok(with_providers(settings, providers))
                });
            }
            "secretSettings.remove" => {
                self.revealed.remove(&id);
                self.change(engine, move |settings| {
                    let mut providers = providers_of(&settings);
                    providers.remove(&id);
                    Ok(with_providers(settings, providers))
                });
            }
            _ => return false,
        }
        true
    }
}

impl SecretSettings {
    fn set_open(&mut self, engine: &Engine, open: bool) {
        if open == self.open {
            // Connections' way in reads `supported` as Settings moves.
            self.publish(engine);
            return;
        }
        self.open = open;
        if let Some(reader) = self.session.take() {
            reader.cancel(engine);
        }
        if open {
            self.error.clear();
            self.settings.set_targets(&[self.mc.environment()]);
            self.read_session(engine);
        } else {
            self.settings.set_targets(&[]);
            self.revealed.clear();
        }
        self.publish(engine);
    }

    fn read_session(&mut self, engine: &Engine) {
        let me = self.me.clone();
        self.session = Some(auth_session::read(
            engine,
            &self.mc,
            move |engine, answer| {
                me.run_after(engine, move |s, engine| {
                    s.session = None;
                    // A session the MC would not describe leaves the write to it.
                    s.may_write = answer.ok().and_then(|session| may_manage_secrets(&session));
                    s.publish(engine);
                });
            },
        ));
    }

    fn change(&mut self, engine: &Engine, edit: impl Fn(Json) -> Result<Json, String> + 'static) {
        if !self.open || self.busy || self.may_write == Some(false) {
            return;
        }
        self.busy = true;
        self.error.clear();
        let me = self.me.clone();
        let started = self.settings.change_or_refuse(
            Rc::new(move |settings, _| edit(settings)),
            move |engine, outcome| me.run_after(engine, move |s, engine| s.done(engine, outcome)),
        );
        if let Err(outcome) = started {
            self.done(engine, outcome);
        } else {
            self.publish(engine);
        }
    }

    fn done(&mut self, engine: &Engine, outcome: Outcome) {
        self.busy = false;
        self.error = outcome.failed.into_values().next().unwrap_or_default();
        self.publish(engine);
    }

    fn publish(&self, engine: &Engine) {
        if !self.active {
            return;
        }
        let environment = self.mc.environment();
        let supported = store::with(engine, |s| s.supports(&environment, CAPABILITY));
        let settings = self.settings.settings(&environment);
        let mut providers: Vec<Json> = settings
            .as_ref()
            .map(providers_of)
            .unwrap_or_default()
            .into_iter()
            .map(|(id, provider)| {
                let kind = field(&provider, "kind");
                let shown = self.revealed.contains(&id);
                let account = provider
                    .get("config")
                    .map(|config| field(config, "account"))
                    .unwrap_or("");
                json!({"id": id, "label": field(&provider, "label"), "kind": kind,
                       "kindLabel": kind_label(kind),
                       "account": account, "revealed": shown})
            })
            .collect();
        providers.sort_by(|a, b| field(a, "label").cmp(field(b, "label")));
        let can_manage = self.may_write != Some(false);
        self.bridge.publish(
            engine,
            "secretSettings",
            json!({"supported": supported, "open": self.open,
                   "ready": settings.is_some(),
                   "canManage": can_manage,
                   "manageReason": if can_manage { Json::Null } else { json!(MANAGE_REASON) },
                   "busy": self.busy, "error": or_null(&self.error),
                   "kinds": [{"kind": ONE_PASSWORD, "label": kind_label(ONE_PASSWORD)}],
                   "providers": providers}),
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn managing_secrets_needs_settings_and_the_terminal() {
        let session = json!({"scopes": ["orchestration:operate", "terminal:operate"]});
        assert_eq!(may_manage_secrets(&session), Some(true));
        let no_terminal = json!({"scopes": ["orchestration:read", "orchestration:operate"]});
        assert_eq!(may_manage_secrets(&no_terminal), Some(false));
        let exact = json!({"scopes": ["orchestration:operate", "providers:manage"]});
        assert_eq!(may_manage_secrets(&exact), Some(false));
        let told = json!({"scopes": ["orchestration:operate", "terminal:operate"], "permissions": ["orchestration:operate", "terminal:operate"]});
        assert_eq!(may_manage_secrets(&told), Some(false));
        assert_eq!(may_manage_secrets(&json!({"authenticated": true})), None);
    }

    #[test]
    fn an_id_is_a_slug_the_mc_takes() {
        let none = |_: &str| false;
        assert_eq!(provider_id("Work", &none), "work");
        assert_eq!(provider_id(" Team Vault! ", &none), "team-vault-");
        assert_eq!(provider_id("--", &none), "vault");
        assert_eq!(provider_id("Work", &|id| id == "work"), "work-2");
    }
}
