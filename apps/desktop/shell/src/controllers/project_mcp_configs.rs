//! `projectMcpConfigs`: Settings → MCP connectors' read-only list of the
//! servers projects bring in their own `.mcp.json`, from this shell's MC
//! (`mcpConnectors.projectConfigs`, apps/server-ex HalC2.Mcp.ProjectConfig),
//! whose connectors the page edits. An MC reads a project's file only while
//! the project is trusted; an untrusted one is listed as not loaded. Read
//! when the page opens, when the user's connectors change while it is open
//! (one may now override a project server), and on refresh. Only the latest
//! read lands; the list stays as the last one said until then.
//!
//! Publishes `projectMcpConfigs`: {loading, errors: [string] (the read that
//! failed), projects: [{environmentId, projectId, projectTitle, source, state: loaded | untrusted | error, errors: [string],
//! servers: [{name, transport, command, args, url, envNames, headerNames,
//! overriddenBy}]}]}.
//!
//! Actions: `projectMcpConfigs.refresh`.

use std::rc::Rc;

use ljos::prelude::Engine;
use serde_json::json;

use crate::bridge::Bridge;
use crate::controller::{Controller, Init, Me};
use crate::controllers::navigation::SETTINGS_ROUTE;
use crate::controllers::settings::Settings;
use crate::json::Json;
use crate::mc::Mc;

pub const SECTION: &str = "/settings/mcp-connectors";
const METHOD: &str = "mcpConnectors.projectConfigs";
// The settings whose change can change what the list says.
const CONNECTORS: [&str; 2] = ["mcpConnectors", "disabledMcpConnectors"];

pub struct ProjectMcpConfigs {
    bridge: Bridge,
    me: Me<ProjectMcpConfigs>,
    mc: Rc<dyn Mc>,
    active: bool,
    open: bool,
    generation: u64,
    // The latest read is out.
    waiting: bool,
    // The user's connectors as the latest read saw them.
    read_with: Json,
    // The last answer that landed, or why the read failed.
    shown: Option<Result<Json, String>>,
}

impl Controller for ProjectMcpConfigs {
    fn new(init: Init<'_, Self>) -> Self {
        ProjectMcpConfigs {
            bridge: init.bridge,
            me: init.me,
            mc: init.mc,
            active: false,
            open: false,
            generation: 0,
            waiting: false,
            read_with: Json::Null,
            shown: None,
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
                me.run(engine, |s, engine| {
                    if open != s.open {
                        s.open = open;
                        if open {
                            s.read(engine);
                        }
                    }
                });
            });
        let me = self.me.clone();
        Settings::of(engine).on_settings_changed(move |engine| {
            me.run(engine, |s, engine| {
                if s.open && connectors(engine) != s.read_with {
                    s.read(engine);
                }
            });
        });
        self.open = self
            .bridge
            .published(engine, SETTINGS_ROUTE)
            .is_some_and(|r| opened(&r));
        if self.open {
            self.read(engine);
        } else {
            self.publish(engine);
        }
    }

    fn handle(&mut self, engine: &Engine, action: &str, _payload: &Json) -> bool {
        if !self.active || action != "projectMcpConfigs.refresh" {
            return false;
        }
        self.read(engine);
        true
    }
}

/// Whether the route is the MCP connectors page.
fn opened(route: &Json) -> bool {
    route.get("kind").and_then(Json::as_str) == Some("settings")
        && route.get("section").and_then(Json::as_str) == Some(SECTION)
}

/// The user's connectors as the settings say now.
fn connectors(engine: &Engine) -> Json {
    let settings = Settings::of(engine);
    Json::Array(
        CONNECTORS
            .iter()
            .map(|k| settings.value(k).unwrap_or(Json::Null))
            .collect(),
    )
}

impl ProjectMcpConfigs {
    fn read(&mut self, engine: &Engine) {
        self.generation += 1;
        let generation = self.generation;
        self.waiting = true;
        self.read_with = connectors(engine);
        self.publish(engine);
        let me = self.me.clone();
        self.mc.call(
            &self.mc.environment(),
            METHOD,
            json!({}),
            Box::new(move |engine: &Engine, result| {
                me.run(engine, |s, engine| {
                    if generation != s.generation {
                        return;
                    }
                    s.waiting = false;
                    s.shown = Some(result.map_err(|error| {
                        if error.message.is_empty() {
                            "The MC did not say why.".into()
                        } else {
                            error.message
                        }
                    }));
                    s.publish(engine);
                });
            }),
        );
    }

    fn publish(&self, engine: &Engine) {
        if !self.active {
            return;
        }
        let environment = self.mc.environment();
        let mut projects = Vec::new();
        let mut errors = Vec::new();
        match &self.shown {
            None => {}
            Some(Err(message)) => errors.push(json!(message)),
            Some(Ok(answer)) => {
                let rows = answer
                    .get("projects")
                    .and_then(Json::as_array)
                    .into_iter()
                    .flatten();
                for row in rows {
                    projects.push(json!({
                        "environmentId": environment,
                        "projectId": text(row, "projectId"),
                        "projectTitle": text(row, "projectTitle"),
                        "source": text(row, "source"),
                        "state": text(row, "state"),
                        "errors": strings(row.get("errors")),
                        "servers": row.get("servers").cloned().unwrap_or_else(|| json!([])),
                    }));
                }
            }
        }
        self.bridge.publish(
            engine,
            "projectMcpConfigs",
            json!({"loading": self.waiting, "errors": errors, "projects": projects}),
        );
    }
}

fn text<'a>(value: &'a Json, key: &str) -> &'a str {
    value.get(key).and_then(Json::as_str).unwrap_or("")
}

fn strings(value: Option<&Json>) -> Json {
    Json::Array(
        value
            .and_then(Json::as_array)
            .into_iter()
            .flatten()
            .filter(|v| v.is_string())
            .cloned()
            .collect(),
    )
}
