//! `appTemplates` controller: catalog browsing, template installation/removal,
//! and creating a new project from a template on any connected MC.
//!
//! Publishes `appTemplates`:
//! `{ open, environmentId, environmentLabel, loading, creating, installing,
//!    error, pendingUnsignedUrl, pendingUnsignedMessage, category, query,
//!    selectedId, templates, filteredTemplates }`.
//!
//! Actions:
//! - `templates.open` `{ environmentId?, templateId? }`
//! - `templates.close`
//! - `templates.select` `{ id }`
//! - `templates.filter` `{ category?, query? }`
//! - `templates.refresh` `{ environmentId? }`
//! - `templates.rescan` `{ environmentId? }`
//! - `templates.install` `{ url?, acceptUnsigned?, zipBase64? }`
//! - `templates.cancelUnsigned`
//! - `templates.uninstall` `{ id }`
//! - `templates.create` `{ templateId, name, prompt, options?, runBootstrap? }`

use ljos::prelude::Engine;
use serde_json::{Map, json};

use crate::bridge::Bridge;
use crate::commands::Commands;
use crate::controller::{self, Controller, Init, Me};
use crate::controllers::drafts;
use crate::controllers::projects;
use crate::controllers::toasts::Toasts;
use crate::json::Json;
use crate::store;

const KEY: &str = "appTemplates";
pub const OPEN_COMMAND: &str = "app.newFromTemplate";

#[derive(Clone, Debug, PartialEq, Eq)]
struct PendingCreated {
    environment_id: String,
    project_id: String,
    initial_prompt: String,
}

/// Pure, testable state machine for the app templates dialog.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct CatalogState {
    pub open: bool,
    pub environment_id: String,
    pub environment_label: String,
    pub loading: bool,
    pub creating: bool,
    pub installing: bool,
    pub error: String,
    pub pending_unsigned_url: String,
    pub pending_unsigned_message: String,
    pub category: String,
    pub query: String,
    pub selected_id: String,
    pub templates: Vec<Json>,
}

impl CatalogState {
    pub fn new() -> Self {
        Self {
            category: "all".into(),
            ..Self::default()
        }
    }

    pub fn open_for(&mut self, env_id: &str, env_label: &str, preselect: Option<&str>) {
        if self.environment_id != env_id {
            self.templates.clear();
            self.selected_id.clear();
        }
        self.open = true;
        self.loading = false;
        self.installing = false;
        self.creating = false;
        self.environment_id = env_id.to_owned();
        self.environment_label = env_label.to_owned();
        self.error.clear();
        self.pending_unsigned_url.clear();
        self.pending_unsigned_message.clear();
        if let Some(id) = preselect.filter(|s| !s.is_empty()) {
            self.selected_id = id.to_owned();
        }
    }

    pub fn close(&mut self) {
        self.open = false;
        self.loading = false;
        self.installing = false;
        self.creating = false;
        self.error.clear();
        self.pending_unsigned_url.clear();
        self.pending_unsigned_message.clear();
    }

    pub fn clear_pending_unsigned(&mut self) {
        self.pending_unsigned_url.clear();
        self.pending_unsigned_message.clear();
    }

    pub fn switch_environment(&mut self, env_id: &str, env_label: &str) -> bool {
        let changed = self.environment_id != env_id;
        if changed {
            self.templates.clear();
            self.selected_id.clear();
            self.loading = false;
            self.installing = false;
            self.creating = false;
            self.error.clear();
            self.clear_pending_unsigned();
        }
        self.environment_id = env_id.to_owned();
        self.environment_label = env_label.to_owned();
        changed
    }

    pub fn select(&mut self, id: &str) {
        if !id.is_empty() {
            self.selected_id = id.to_owned();
            self.error.clear();
        }
    }

    pub fn set_filter(&mut self, category: Option<&str>, query: Option<&str>) {
        if let Some(cat) = category {
            self.category = if cat.is_empty() {
                "all".into()
            } else {
                cat.to_owned()
            };
        }
        if let Some(q) = query {
            self.query = q.to_owned();
        }
        self.ensure_valid_selection();
    }

    pub fn apply_list(&mut self, items: Vec<Json>) {
        self.loading = false;
        self.templates = items;
        self.error.clear();
        self.ensure_valid_selection();
    }

    pub fn filtered_ids(&self) -> Vec<String> {
        let q = self.query.trim().to_lowercase();
        let cat = self.category.as_str();
        self.templates
            .iter()
            .filter(|entry| {
                let entry_cat = entry
                    .get("category")
                    .and_then(Json::as_str)
                    .unwrap_or("other");
                if cat != "all" && entry_cat != cat {
                    return false;
                }
                if q.is_empty() {
                    return true;
                }
                let id = entry.get("id").and_then(Json::as_str).unwrap_or("");
                let name = entry.get("name").and_then(Json::as_str).unwrap_or("");
                let desc = entry
                    .get("description")
                    .and_then(Json::as_str)
                    .unwrap_or("");
                let stack = entry
                    .get("stack")
                    .and_then(|s| s.get("summary"))
                    .and_then(Json::as_str)
                    .unwrap_or("");
                let tags = entry
                    .get("tags")
                    .and_then(Json::as_array)
                    .map(|arr| {
                        arr.iter()
                            .filter_map(Json::as_str)
                            .collect::<Vec<_>>()
                            .join(" ")
                    })
                    .unwrap_or_default();
                let hay = format!("{id} {name} {desc} {stack} {tags}").to_lowercase();
                hay.contains(&q)
            })
            .filter_map(|e| e.get("id").and_then(Json::as_str).map(String::from))
            .collect()
    }

    pub fn ensure_valid_selection(&mut self) {
        let visible = self.filtered_ids();
        if visible.is_empty() {
            self.selected_id.clear();
            return;
        }
        if !visible.iter().any(|id| id == &self.selected_id) {
            self.selected_id = visible[0].clone();
        }
    }

    pub fn to_json(&self) -> Json {
        let visible: std::collections::HashSet<String> = self.filtered_ids().into_iter().collect();
        let filtered: Vec<Json> = self
            .templates
            .iter()
            .filter(|e| {
                e.get("id")
                    .and_then(Json::as_str)
                    .is_some_and(|id| visible.contains(id))
            })
            .cloned()
            .collect();
        json!({
            "open": self.open,
            "environmentId": self.environment_id,
            "environmentLabel": self.environment_label,
            "loading": self.loading,
            "creating": self.creating,
            "installing": self.installing,
            "error": self.error,
            "pendingUnsignedUrl": self.pending_unsigned_url,
            "pendingUnsignedMessage": self.pending_unsigned_message,
            "category": self.category,
            "query": self.query,
            "selectedId": self.selected_id,
            "templates": self.templates,
            "filteredTemplates": filtered,
        })
    }
}

pub struct AppTemplates {
    bridge: Bridge,
    me: Me<AppTemplates>,
    active: bool,
    state: CatalogState,
    list_generation: u64,
    dialog_session: u64,
    pending_created: Option<PendingCreated>,
}

impl Controller for AppTemplates {
    fn new(init: Init<'_, Self>) -> Self {
        Self {
            bridge: init.bridge,
            me: init.me,
            active: false,
            state: CatalogState::new(),
            list_generation: 0,
            dialog_session: 0,
            pending_created: None,
        }
    }

    fn activate(&mut self, engine: &Engine) {
        if self.active {
            return;
        }
        self.active = true;
        let me = self.me.clone();
        store::on_changed(engine, move |engine| {
            me.run(engine, |c, engine| c.store_changed(engine));
        });

        let commands = Commands::of(engine);
        commands.add(engine, OPEN_COMMAND, "New app from template", |engine| {
            Bridge::of(engine).dispatch(engine, "templates.open", json!({}));
        });
        commands.set_terms(
            OPEN_COMMAND,
            &[
                "template", "new app", "starter", "scaffold", "elixir", "ash", "ljos", "mise",
            ],
        );
        self.publish(engine);
    }

    fn handle(&mut self, engine: &Engine, action: &str, payload: &Json) -> bool {
        let text = |name: &str| {
            payload
                .get(name)
                .and_then(Json::as_str)
                .unwrap_or("")
                .to_owned()
        };
        match action {
            "templates.open" => {
                let env_hint = payload.get("environmentId").and_then(Json::as_str);
                let preselect = payload.get("templateId").and_then(Json::as_str);
                self.open_dialog(engine, env_hint, preselect);
                true
            }
            "templates.close" => {
                self.list_generation = self.list_generation.wrapping_add(1);
                self.dialog_session = self.dialog_session.wrapping_add(1);
                self.state.close();
                self.publish(engine);
                true
            }
            "templates.cancelUnsigned" => {
                self.state.clear_pending_unsigned();
                self.publish(engine);
                true
            }
            "templates.select" => {
                self.state.select(&text("id"));
                self.publish(engine);
                true
            }
            "templates.filter" => {
                let cat = payload.get("category").and_then(Json::as_str);
                let q = payload.get("query").and_then(Json::as_str);
                self.state.set_filter(cat, q);
                self.publish(engine);
                true
            }
            "templates.refresh" => {
                let env_hint = payload.get("environmentId").and_then(Json::as_str);
                self.maybe_switch_environment(engine, env_hint);
                self.fetch_list(engine, false);
                true
            }
            "templates.rescan" => {
                let env_hint = payload.get("environmentId").and_then(Json::as_str);
                self.maybe_switch_environment(engine, env_hint);
                self.fetch_list(engine, true);
                true
            }
            "templates.install" => {
                self.install_template(engine, payload);
                true
            }
            "templates.uninstall" => {
                let id = text("id");
                self.uninstall_template(engine, &id);
                true
            }
            "templates.create" => {
                self.create_app(engine, payload);
                true
            }
            _ => false,
        }
    }
}

impl AppTemplates {
    fn maybe_switch_environment(&mut self, engine: &Engine, env_hint: Option<&str>) {
        if (env_hint.is_some() || self.state.environment_id.is_empty())
            && let Some((env_id, label)) = resolve_environment(engine, env_hint)
            && self.state.switch_environment(&env_id, &label)
        {
            self.dialog_session = self.dialog_session.wrapping_add(1);
        }
    }

    fn publish(&self, engine: &Engine) {
        self.bridge.publish(engine, KEY, self.state.to_json());
    }

    fn is_active_session(&self, session: u64, env_id: &str) -> bool {
        self.state.open && self.dialog_session == session && self.state.environment_id == env_id
    }

    fn open_dialog(&mut self, engine: &Engine, env_hint: Option<&str>, preselect: Option<&str>) {
        let Some((env_id, label)) = resolve_environment(engine, env_hint) else {
            controller::with::<Toasts, _>(engine, |t, e| {
                t.error(
                    e,
                    "No environment connected",
                    "Connect to a Mission Control environment to browse app templates.",
                );
            });
            return;
        };
        self.dialog_session = self.dialog_session.wrapping_add(1);
        self.state.open_for(&env_id, &label, preselect);
        self.publish(engine);
        self.fetch_list(engine, false);
    }

    fn fetch_list(&mut self, engine: &Engine, rescan: bool) {
        let Some(mc) = controller::mc(engine) else {
            return;
        };
        let env_id = self.state.environment_id.clone();
        if env_id.is_empty() {
            return;
        }
        self.list_generation = self.list_generation.wrapping_add(1);
        let generation = self.list_generation;
        let expected_env = env_id.clone();

        self.state.loading = true;
        self.state.error.clear();
        self.publish(engine);
        let method = if rescan {
            "templates.rescan"
        } else {
            "templates.list"
        };
        let me = self.me.clone();
        mc.call(
            &env_id,
            method,
            json!({}),
            Box::new(move |engine, result| {
                me.run(engine, |c, engine| {
                    if c.list_generation != generation || c.state.environment_id != expected_env {
                        return;
                    }
                    match result {
                        Ok(value) => {
                            let items = value
                                .get("templates")
                                .and_then(Json::as_array)
                                .cloned()
                                .unwrap_or_default();
                            c.state.apply_list(items);
                        }
                        Err(err) => {
                            c.state.loading = false;
                            c.state.templates.clear();
                            c.state.selected_id.clear();
                            c.state.error = err.message;
                        }
                    }
                    c.publish(engine);
                });
            }),
        );
    }

    fn install_template(&mut self, engine: &Engine, payload: &Json) {
        if self.state.installing {
            return;
        }
        let Some(mc) = controller::mc(engine) else {
            return;
        };
        let env_id = self.state.environment_id.clone();
        if env_id.is_empty() {
            return;
        }
        let mut rpc_input = Map::new();
        let mut url_for_prompt: Option<String> = None;
        if let Some(url) = payload.get("url").and_then(Json::as_str).map(str::trim)
            && !url.is_empty()
        {
            rpc_input.insert("url".into(), json!(url));
            let accept = payload
                .get("acceptUnsigned")
                .and_then(Json::as_bool)
                .unwrap_or(false);
            rpc_input.insert("acceptUnsigned".into(), json!(accept));
            url_for_prompt = Some(url.to_owned());
        } else if let Some(b64) = payload.get("zipBase64").and_then(Json::as_str)
            && !b64.is_empty()
        {
            rpc_input.insert("zipBase64".into(), json!(b64));
        } else {
            self.state.error = "Provide a template zip URL to install.".into();
            self.publish(engine);
            return;
        }

        self.state.installing = true;
        self.state.error.clear();
        self.state.clear_pending_unsigned();
        self.publish(engine);

        let session = self.dialog_session;
        let expected_env = env_id.clone();
        let me = self.me.clone();
        mc.call(
            &env_id,
            "templates.install",
            Json::Object(rpc_input),
            Box::new(move |engine, result| {
                me.run(engine, |c, engine| {
                    let active_session = c.is_active_session(session, &expected_env);
                    let same_open_env = c.state.open && c.state.environment_id == expected_env;
                    if active_session {
                        c.state.installing = false;
                    }
                    match result {
                        Ok(value) => {
                            let id = value
                                .get("template")
                                .and_then(|t| t.get("id"))
                                .and_then(Json::as_str)
                                .unwrap_or("")
                                .to_owned();
                            let name = value
                                .get("template")
                                .and_then(|t| t.get("name"))
                                .and_then(Json::as_str)
                                .unwrap_or(&id)
                                .to_owned();
                            let passed_over_reason = install_passed_over_reason(&value);
                            if active_session && !id.is_empty() {
                                c.state.selected_id = id;
                            }
                            if let Some(reason) = passed_over_reason {
                                let detail = if reason.is_empty() {
                                    format!(
                                        "{name} was saved, but the bundled version is newer or equal and remains active."
                                    )
                                } else {
                                    format!("{name} was saved. {reason}")
                                };
                                controller::with::<Toasts, _>(engine, |t, e| {
                                    t.show(
                                        e,
                                        "info",
                                        "Bundled template kept",
                                        &detail,
                                        None,
                                        5000,
                                    );
                                });
                            } else {
                                controller::with::<Toasts, _>(engine, |t, e| {
                                    t.show(
                                        e,
                                        "success",
                                        "Template installed",
                                        &format!("{name} is ready to use."),
                                        None,
                                        4000,
                                    );
                                });
                            }
                            if same_open_env {
                                c.fetch_list(engine, false);
                            } else if active_session {
                                c.publish(engine);
                            }
                        }
                        Err(err) => {
                            let is_unsigned = err.detail.get("_tag").and_then(Json::as_str)
                                == Some("TemplateUnsigned");
                            if active_session && is_unsigned && let Some(url) = url_for_prompt {
                                c.state.pending_unsigned_url = url;
                                c.state.pending_unsigned_message = err.message;
                            } else {
                                if active_session {
                                    c.state.error = err.message.clone();
                                }
                                controller::with::<Toasts, _>(engine, |t, e| {
                                    t.error(e, "Template install failed", &err.message);
                                });
                            }
                            if active_session {
                                c.publish(engine);
                            }
                        }
                    }
                });
            }),
        );
    }

    fn uninstall_template(&mut self, engine: &Engine, id: &str) {
        if id.is_empty() || self.state.installing {
            return;
        }
        let Some(mc) = controller::mc(engine) else {
            return;
        };
        let env_id = self.state.environment_id.clone();
        if env_id.is_empty() {
            return;
        }
        self.state.installing = true;
        self.state.error.clear();
        self.publish(engine);

        let session = self.dialog_session;
        let expected_env = env_id.clone();
        let template_id = id.to_owned();
        let me = self.me.clone();
        mc.call(
            &env_id,
            "templates.uninstall",
            json!({ "id": template_id }),
            Box::new(move |engine, result| {
                me.run(engine, |c, engine| {
                    let active_session = c.is_active_session(session, &expected_env);
                    let same_open_env = c.state.open && c.state.environment_id == expected_env;
                    if active_session {
                        c.state.installing = false;
                    }
                    match result {
                        Ok(_) => {
                            controller::with::<Toasts, _>(engine, |t, e| {
                                t.show(
                                    e,
                                    "info",
                                    "Template removed",
                                    "The installed template package was removed.",
                                    None,
                                    3500,
                                );
                            });
                            if same_open_env {
                                c.fetch_list(engine, false);
                            } else if active_session {
                                c.publish(engine);
                            }
                        }
                        Err(err) => {
                            if active_session {
                                c.state.error = err.message.clone();
                                c.publish(engine);
                            }
                            controller::with::<Toasts, _>(engine, |t, e| {
                                t.error(e, "Could not remove template", &err.message);
                            });
                        }
                    }
                });
            }),
        );
    }

    fn create_app(&mut self, engine: &Engine, payload: &Json) {
        if self.state.creating {
            return;
        }
        let Some(mc) = controller::mc(engine) else {
            return;
        };
        let env_id = self.state.environment_id.clone();
        if env_id.is_empty() {
            self.state.error = "No connected environment selected.".into();
            self.publish(engine);
            return;
        }
        let template_id = payload
            .get("templateId")
            .and_then(Json::as_str)
            .filter(|s| !s.is_empty())
            .unwrap_or(&self.state.selected_id)
            .to_owned();
        let name = payload
            .get("name")
            .and_then(Json::as_str)
            .unwrap_or("")
            .trim()
            .to_owned();
        let prompt = payload
            .get("prompt")
            .and_then(Json::as_str)
            .unwrap_or("")
            .trim()
            .to_owned();

        if template_id.is_empty() {
            self.state.error = "Choose a template first.".into();
            self.publish(engine);
            return;
        }
        if let Some(entry) = self
            .state
            .templates
            .iter()
            .find(|t| t.get("id").and_then(Json::as_str) == Some(template_id.as_str()))
            && entry.get("status").and_then(Json::as_str) != Some("ready")
        {
            let reason = entry
                .get("error")
                .and_then(Json::as_str)
                .unwrap_or("This template package has errors and cannot be used.");
            self.state.error = reason.to_owned();
            self.publish(engine);
            return;
        }
        if name.is_empty() {
            self.state.error = "Give your new app a name.".into();
            self.publish(engine);
            return;
        }

        let mut rpc_input = Map::new();
        rpc_input.insert("templateId".into(), json!(template_id));
        rpc_input.insert("name".into(), json!(name));
        if !prompt.is_empty() {
            rpc_input.insert("prompt".into(), json!(prompt));
        }
        if let Some(opts) = payload.get("options").and_then(Json::as_object) {
            rpc_input.insert("options".into(), Json::Object(opts.clone()));
        }
        if let Some(run_boot) = payload.get("runBootstrap").and_then(Json::as_bool) {
            rpc_input.insert("runBootstrap".into(), json!(run_boot));
        }

        self.state.creating = true;
        self.state.error.clear();
        self.publish(engine);

        let session = self.dialog_session;
        let me = self.me.clone();
        let env_for_cb = env_id.clone();
        mc.call(
            &env_id,
            "templates.createApp",
            Json::Object(rpc_input),
            Box::new(move |engine, result| {
                me.run(engine, |c, engine| {
                    let active_session = c.is_active_session(session, &env_for_cb);
                    if active_session {
                        c.state.creating = false;
                    }
                    match result {
                        Ok(value) => {
                            let project_id = value
                                .get("projectId")
                                .and_then(Json::as_str)
                                .unwrap_or("")
                                .to_owned();
                            let title = value
                                .get("title")
                                .and_then(Json::as_str)
                                .unwrap_or(&name)
                                .to_owned();
                            let initial_prompt = value
                                .get("initialPrompt")
                                .and_then(Json::as_str)
                                .unwrap_or("")
                                .to_owned();

                            let failed_bootstrap = value
                                .get("bootstrap")
                                .and_then(Json::as_array)
                                .and_then(|steps| {
                                    steps.iter().find(|s| {
                                        s.get("status").and_then(Json::as_str) == Some("failed")
                                    })
                                })
                                .and_then(|s| {
                                    s.get("message")
                                        .and_then(Json::as_str)
                                        .or_else(|| s.get("command").and_then(Json::as_str))
                                })
                                .map(str::to_owned);
                            let commit_error = value
                                .get("commitError")
                                .and_then(Json::as_str)
                                .filter(|s| !s.is_empty())
                                .map(str::to_owned);

                            if active_session {
                                c.state.close();
                            }
                            c.publish(engine);

                            if let Some(warning) = failed_bootstrap.or(commit_error) {
                                controller::with::<Toasts, _>(engine, |t, e| {
                                    t.show(
                                        e,
                                        "warning",
                                        "App scaffolded with warnings",
                                        &format!(
                                            "{title} was created, but setup reported: {warning}"
                                        ),
                                        None,
                                        6500,
                                    );
                                });
                            } else {
                                controller::with::<Toasts, _>(engine, |t, e| {
                                    t.show(
                                        e,
                                        "success",
                                        "App scaffolded",
                                        &format!(
                                            "{title} is ready. Review the prompt and press Send to start building."
                                        ),
                                        None,
                                        5000,
                                    );
                                });
                            }

                            if !project_id.is_empty() {
                                c.open_created_draft(
                                    engine,
                                    &env_for_cb,
                                    &project_id,
                                    &initial_prompt,
                                );
                            }
                        }
                        Err(err) => {
                            if active_session {
                                c.state.error = err.message.clone();
                                c.publish(engine);
                            }
                            controller::with::<Toasts, _>(engine, |t, e| {
                                t.error(e, "Could not create app", &err.message);
                            });
                        }
                    }
                });
            }),
        );
    }

    fn open_created_draft(
        &mut self,
        engine: &Engine,
        environment_id: &str,
        project_id: &str,
        initial_prompt: &str,
    ) {
        let key = format!("{environment_id}:{project_id}");
        if store::with(engine, |s| s.project(&key)).is_some() {
            projects::follow_in_sidebar(engine, environment_id, project_id);
            if let Some(draft_id) = drafts::start(engine, environment_id, project_id)
                && !initial_prompt.is_empty()
            {
                drafts::set_text(engine, &draft_id, initial_prompt);
            }
        } else {
            self.pending_created = Some(PendingCreated {
                environment_id: environment_id.to_owned(),
                project_id: project_id.to_owned(),
                initial_prompt: initial_prompt.to_owned(),
            });
        }
    }

    fn store_changed(&mut self, engine: &Engine) {
        if let Some(pending) = &self.pending_created {
            let key = format!("{}:{}", pending.environment_id, pending.project_id);
            if store::with(engine, |s| s.project(&key)).is_some() {
                let pending = self.pending_created.take().unwrap();
                projects::follow_in_sidebar(engine, &pending.environment_id, &pending.project_id);
                if let Some(draft_id) =
                    drafts::start(engine, &pending.environment_id, &pending.project_id)
                    && !pending.initial_prompt.is_empty()
                {
                    drafts::set_text(engine, &draft_id, &pending.initial_prompt);
                }
            }
        }
    }
}

fn resolve_environment(engine: &Engine, hint: Option<&str>) -> Option<(String, String)> {
    let own = controller::mc(engine)
        .map(|mc| mc.environment())
        .unwrap_or_default();
    store::with(engine, |s| {
        let label = |id: &str| {
            let raw = s
                .environment(id)
                .get("label")
                .and_then(Json::as_str)
                .unwrap_or("")
                .to_owned();
            if raw.is_empty() { id.to_owned() } else { raw }
        };
        if let Some(h) = hint.filter(|e| !e.is_empty())
            && s.environment_online(h)
        {
            return Some((h.to_owned(), label(h)));
        }
        if !own.is_empty() && s.environment_online(&own) {
            return Some((own.clone(), label(&own)));
        }
        s.environments()
            .into_iter()
            .find(|id| s.environment_online(id))
            .map(|id| {
                let l = label(&id);
                (id, l)
            })
    })
}

fn install_passed_over_reason(value: &Json) -> Option<&str> {
    let passed_over = value
        .get("template")
        .and_then(|t| t.get("passedOver"))
        .filter(|v| !v.is_null())?;
    Some(
        passed_over
            .get("reason")
            .and_then(Json::as_str)
            .unwrap_or(""),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    fn sample_entry(id: &str, category: &str, name: &str, tags: &[&str]) -> Json {
        json!({
            "id": id,
            "name": name,
            "category": category,
            "description": format!("{name} starter"),
            "stack": { "summary": "Elixir + Ash + Ljós" },
            "tags": tags,
        })
    }

    #[test]
    fn detects_passed_over_object_on_install_result() {
        let with_reason = json!({
            "template": {
                "id": "desktop-app",
                "name": "Desktop App",
                "passedOver": {
                    "version": "1.0.0",
                    "reason": "User template version 1.0.0 is not newer than bundled version 1.0.0."
                }
            }
        });
        assert_eq!(
            install_passed_over_reason(&with_reason),
            Some("User template version 1.0.0 is not newer than bundled version 1.0.0.")
        );

        let without_reason = json!({
            "template": {
                "id": "desktop-app",
                "passedOver": { "version": "1.0.0" }
            }
        });
        assert_eq!(install_passed_over_reason(&without_reason), Some(""));

        let null_passed_over = json!({
            "template": {
                "id": "desktop-app",
                "passedOver": null
            }
        });
        assert_eq!(install_passed_over_reason(&null_passed_over), None);

        let normal_install = json!({
            "template": {
                "id": "my-app",
                "name": "My App"
            }
        });
        assert_eq!(install_passed_over_reason(&normal_install), None);
    }

    #[test]
    fn open_for_clears_stale_catalog_when_environment_changes() {
        let mut state = CatalogState::new();
        state.open_for("env-a", "Env A", None);
        state.apply_list(vec![sample_entry(
            "desktop-app",
            "desktop",
            "Desktop App",
            &[],
        )]);
        assert_eq!(state.templates.len(), 1);
        assert_eq!(state.selected_id, "desktop-app");

        state.open_for("env-b", "Env B", None);
        assert!(state.templates.is_empty());
        assert!(state.selected_id.is_empty());
        assert_eq!(state.environment_id, "env-b");
    }

    #[test]
    fn switch_environment_clears_inflight_flags_and_pending_unsigned() {
        let mut state = CatalogState::new();
        state.open_for("env-a", "Env A", None);
        state.apply_list(vec![sample_entry(
            "desktop-app",
            "desktop",
            "Desktop App",
            &[],
        )]);
        state.loading = true;
        state.installing = true;
        state.creating = true;
        state.error = "previous error".into();
        state.pending_unsigned_url = "https://example.com/tpl.zip".into();
        state.pending_unsigned_message = "Unsigned archive".into();

        // Same environment preserves in-flight flags and pending confirmation
        assert!(!state.switch_environment("env-a", "Env A renamed"));
        assert!(state.installing);
        assert!(state.creating);
        assert_eq!(state.pending_unsigned_url, "https://example.com/tpl.zip");
        assert_eq!(state.environment_label, "Env A renamed");

        // Switching environments resets flags, error, catalog, and pending unsigned state
        assert!(state.switch_environment("env-b", "Env B"));
        assert!(!state.loading);
        assert!(!state.installing);
        assert!(!state.creating);
        assert!(state.error.is_empty());
        assert!(state.pending_unsigned_url.is_empty());
        assert!(state.pending_unsigned_message.is_empty());
        assert!(state.templates.is_empty());
        assert!(state.selected_id.is_empty());
        assert_eq!(state.environment_id, "env-b");
        assert_eq!(state.environment_label, "Env B");
    }

    #[test]
    fn filtering_and_selection_stays_consistent() {
        let mut state = CatalogState::new();
        state.open_for("env-1", "Local", None);
        state.apply_list(vec![
            sample_entry("desktop-app", "desktop", "Desktop App", &["ljos"]),
            sample_entry("web-app", "web", "Web App", &["ljos-web"]),
            sample_entry("finance", "business", "Finance", &["ljos-office"]),
        ]);
        assert_eq!(state.selected_id, "desktop-app");

        state.set_filter(Some("business"), None);
        assert_eq!(state.filtered_ids(), vec!["finance"]);
        assert_eq!(state.selected_id, "finance");

        state.set_filter(Some("all"), Some("ljos-web"));
        assert_eq!(state.filtered_ids(), vec!["web-app"]);
        assert_eq!(state.selected_id, "web-app");

        state.set_filter(Some("all"), Some("does-not-match-anything"));
        assert!(state.filtered_ids().is_empty());
        assert!(state.selected_id.is_empty());

        state.pending_unsigned_url = "https://example.com/tpl.zip".into();
        state.pending_unsigned_message = "Unsigned package".into();
        state.close();
        assert!(!state.open);
        assert!(state.pending_unsigned_url.is_empty());
        assert!(state.pending_unsigned_message.is_empty());
    }

    #[derive(Clone, Debug)]
    enum Op {
        Open(Option<String>),
        Close,
        Select(String),
        Category(String),
        Query(String),
        ApplyList(Vec<(String, String)>),
    }

    fn op_strategy() -> impl Strategy<Value = Op> {
        let id = prop_oneof![
            Just("desktop-app".to_string()),
            Just("web-app".to_string()),
            Just("finance".to_string()),
            Just("video-chat".to_string()),
            Just("unknown".to_string()),
        ];
        let cat = prop_oneof![
            Just("all".to_string()),
            Just("desktop".to_string()),
            Just("web".to_string()),
            Just("business".to_string()),
            Just("communications".to_string()),
        ];
        let query = prop_oneof![
            Just("".to_string()),
            Just("web".to_string()),
            Just("finance".to_string()),
            Just("zzz-no-match".to_string()),
        ];
        let list = prop::collection::vec((id.clone(), cat.clone()), 0..6);
        prop_oneof![
            prop::option::of(id.clone()).prop_map(Op::Open),
            Just(Op::Close),
            id.prop_map(Op::Select),
            cat.prop_map(Op::Category),
            query.prop_map(Op::Query),
            list.prop_map(Op::ApplyList),
        ]
    }

    proptest! {
        #[test]
        fn catalog_state_machine_invariants(ops in prop::collection::vec(op_strategy(), 1..40)) {
            let mut state = CatalogState::new();
            for op in ops {
                match op {
                    Op::Open(pre) => {
                        state.open_for("env-1", "Local", pre.as_deref());
                        prop_assert!(state.open);
                        prop_assert!(state.error.is_empty());
                    }
                    Op::Close => {
                        state.close();
                        prop_assert!(!state.open);
                        prop_assert!(state.error.is_empty());
                    }
                    Op::Select(id) => {
                        state.select(&id);
                        prop_assert_eq!(&state.selected_id, &id);
                    }
                    Op::Category(cat) => {
                        state.set_filter(Some(&cat), None);
                        let visible = state.filtered_ids();
                        if !visible.is_empty() {
                            prop_assert!(visible.contains(&state.selected_id));
                        }
                    }
                    Op::Query(q) => {
                        state.set_filter(None, Some(&q));
                        let visible = state.filtered_ids();
                        if !visible.is_empty() {
                            prop_assert!(visible.contains(&state.selected_id));
                        }
                    }
                    Op::ApplyList(pairs) => {
                        let entries: Vec<Json> = pairs
                            .into_iter()
                            .enumerate()
                            .map(|(idx, (id, cat))| {
                                sample_entry(&format!("{id}-{idx}"), &cat, &id, &[&cat])
                            })
                            .collect();
                        state.apply_list(entries);
                        prop_assert!(!state.loading);
                        let visible = state.filtered_ids();
                        if !visible.is_empty() {
                            prop_assert!(visible.contains(&state.selected_id));
                        }
                    }
                }
                let snapshot = state.to_json();
                let filtered = snapshot["filteredTemplates"].as_array().unwrap();
                prop_assert_eq!(filtered.len(), state.filtered_ids().len());
            }
        }
    }
}
