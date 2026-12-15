//! `storeReclaim`: the notice in Settings → Storage for stores that hold
//! space they cannot give back while running (HalC2.StoreSpace). While the
//! section shows it follows a `storeSpace` subscription per machine of the
//! cluster; one notice lists every machine the MC suggests reclaiming on,
//! largest first.
//!
//! Publishes `storeReclaim`: {rows [{environmentId, label, size ("2.7 GiB"),
//! command (the doctor command for that machine's data), canReclaim (a
//! service runs that MC, so it can restart to reclaim), offline ("about N
//! min"), failure (why the last reclaim failed, empty for none), busy}]}.
//!
//! Actions (`storeReclaim.`): `copy {environmentId}` (the command onto the
//! clipboard), `dismiss {environmentId}` (hides that machine's row on every
//! client, server.dismissStoreReclaim), `reclaim {environmentId}` (after the
//! user confirmed: server.reclaimStoreSpace, which restarts that MC).

use std::collections::{BTreeSet, HashMap};
use std::rc::Rc;

use ljos::prelude::Engine;
use serde_json::json;

use crate::bridge::Bridge;
use crate::controller::{self, Controller, Init, Me};
use crate::controllers::navigation::SETTINGS_ROUTE;
use crate::controllers::settings_scope::SettingsScope;
use crate::controllers::toasts::Toasts;
use crate::json::Json;
use crate::mc::{Frame, Mc, McError, SubId};
use crate::settings_page;
use crate::store;

const KEY: &str = "storeReclaim";
const SECTION: &str = "/settings/storage";
const GIB: f64 = 1024.0 * 1024.0 * 1024.0;

/// Bytes as the notice says them: "2.7 GiB".
pub fn gib(bytes: f64) -> String {
    format!("{:.1} GiB", bytes / GIB)
}

/// How long the MC is away while it rewrites a store of `live` bytes: about
/// a minute for every 2 GiB, at least one.
pub fn offline_minutes(live: f64) -> i64 {
    ((live / GIB / 2.0).ceil() as i64).max(1)
}

/// The notice's rows from each environment's status, labelled by `label`:
/// those the MC suggests reclaiming on or whose reclaim failed, largest
/// first.
pub fn rows(statuses: &[(String, String, Json)]) -> Vec<Json> {
    let mut rows: Vec<(f64, Json)> = statuses
        .iter()
        .filter_map(|(id, label, status)| {
            let suggest = status["suggestReclaim"].as_bool() == Some(true);
            let failure = settings_page::text(status, "reclaimFailure");
            if !suggest && failure.is_empty() {
                return None;
            }
            let free = status["reclaimableBytes"].as_f64().unwrap_or(0.0);
            let live = status["storeBytes"].as_f64().unwrap_or(0.0) - free;
            let row = json!({
                "environmentId": id,
                "label": label,
                "size": gib(free),
                "command": settings_page::text(status, "doctorCommand"),
                "canReclaim": status["canReclaim"].as_bool() == Some(true),
                "offline": format!("about {} min", offline_minutes(live)),
                "failure": failure,
            });
            Some((free, row))
        })
        .collect();
    rows.sort_by(|a, b| b.0.total_cmp(&a.0));
    rows.into_iter().map(|(_, row)| row).collect()
}

#[derive(Default)]
struct Followed {
    subscription: Option<SubId>,
    status: Json,
}

pub struct StoreReclaim {
    bridge: Bridge,
    me: Me<StoreReclaim>,
    mc: Rc<dyn Mc>,
    active: bool,
    open: bool,
    followed: HashMap<String, Followed>,
    busy: BTreeSet<String>,
}

impl Controller for StoreReclaim {
    fn new(init: Init<'_, Self>) -> Self {
        StoreReclaim {
            bridge: init.bridge,
            me: init.me,
            mc: init.mc,
            active: false,
            open: false,
            followed: HashMap::new(),
            busy: BTreeSet::new(),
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
                me.run(engine, |c, engine| {
                    if open != c.open {
                        c.open = open;
                        c.follow(engine);
                    }
                });
            });
        // A machine joining or leaving the cluster while the section shows.
        let me = self.me.clone();
        store::on_changed(engine, move |engine| {
            me.run(engine, |c, engine| {
                if c.open && c.wanted(engine).len() != c.followed.len() {
                    c.follow(engine);
                }
            });
        });
        let route = self
            .bridge
            .published(engine, SETTINGS_ROUTE)
            .unwrap_or(Json::Null);
        self.open = settings_page::shows(&route, &[SECTION]);
        self.follow(engine);
    }

    fn handle(&mut self, engine: &Engine, action: &str, payload: &Json) -> bool {
        let Some(name) = action
            .strip_prefix(KEY)
            .and_then(|rest| rest.strip_prefix('.'))
            .filter(|_| self.active)
        else {
            return false;
        };
        let environment_id = settings_page::text(payload, "environmentId").to_owned();
        let Some(status) = self.followed.get(&environment_id).map(|f| f.status.clone()) else {
            return true;
        };
        match name {
            "copy" => {
                let command = settings_page::text(&status, "doctorCommand");
                if !command.is_empty() {
                    self.bridge.copy_to_clipboard(engine, command);
                }
            }
            "dismiss" => self.act(
                engine,
                &environment_id,
                "server.dismissStoreReclaim",
                "Could not dismiss",
            ),
            "reclaim" => self.act(
                engine,
                &environment_id,
                "server.reclaimStoreSpace",
                "Could not reclaim space",
            ),
            _ => {}
        }
        self.publish(engine);
        true
    }
}

impl StoreReclaim {
    fn wanted(&self, engine: &Engine) -> Vec<String> {
        if self.open {
            store::with(engine, |s| s.environments())
        } else {
            Vec::new()
        }
    }

    fn follow(&mut self, engine: &Engine) {
        let wanted = self.wanted(engine);
        let gone: Vec<String> = self
            .followed
            .keys()
            .filter(|id| !wanted.contains(id))
            .cloned()
            .collect();
        for id in gone {
            if let Some(subscription) = self.followed.remove(&id).and_then(|f| f.subscription) {
                self.mc.unsubscribe(subscription);
            }
        }
        for environment_id in wanted {
            if self.followed.contains_key(&environment_id) {
                continue;
            }
            let mc = store::with(engine, |s| s.mc_serving(&environment_id));
            let me = self.me.clone();
            let id = environment_id.clone();
            let subscription = self.mc.subscribe(
                json!({"type": "storeSpace", "mc": mc}),
                Box::new(move |engine: &Engine, frame: &Frame| {
                    if frame.get("t").and_then(Json::as_str) != Some("storeSpace") {
                        return;
                    }
                    let status = frame.get("status").cloned().unwrap_or(Json::Null);
                    me.run(engine, |c, engine| {
                        if let Some(followed) = c.followed.get_mut(&id) {
                            followed.status = status;
                            c.publish(engine);
                        }
                    });
                }),
                None,
            );
            self.followed.insert(
                environment_id,
                Followed {
                    subscription: Some(subscription),
                    status: Json::Null,
                },
            );
        }
        self.publish(engine);
    }

    fn act(&mut self, _engine: &Engine, environment_id: &str, method: &str, failed: &'static str) {
        if !self.busy.insert(environment_id.to_owned()) {
            return;
        }
        let me = self.me.clone();
        let id = environment_id.to_owned();
        self.mc.call(
            environment_id,
            method,
            json!({}),
            Box::new(move |engine: &Engine, result: Result<Json, McError>| {
                me.run(engine, |c, engine| {
                    c.busy.remove(&id);
                    if let Err(e) = result {
                        controller::with::<Toasts, _>(engine, |toasts, engine| {
                            toasts.error(engine, failed, &e.message);
                        });
                    }
                    c.publish(engine);
                });
            }),
        );
    }

    fn publish(&self, engine: &Engine) {
        if !self.active {
            return;
        }
        let scope = SettingsScope::of(engine);
        let mut statuses: Vec<(String, String, Json)> = self
            .followed
            .iter()
            .map(|(id, f)| (id.clone(), scope.label(engine, id), f.status.clone()))
            .collect();
        statuses.sort_by(|a, b| a.0.cmp(&b.0));
        let rows: Vec<Json> = rows(&statuses)
            .into_iter()
            .map(|mut row| {
                let id = settings_page::text(&row, "environmentId").to_owned();
                row["busy"] = json!(self.busy.contains(&id));
                row
            })
            .collect();
        self.bridge.publish(engine, KEY, json!({"rows": rows}));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn status(free: f64, suggest: bool) -> Json {
        json!({"storeBytes": 4.0 * GIB, "reclaimableBytes": free, "suggestReclaim": suggest,
               "doctorCommand": "mix hal_c2.doctor --fix", "canReclaim": true})
    }

    #[test]
    fn rows_are_the_suggested_ones_largest_first() {
        let rows = rows(&[
            ("a".into(), "Office Mac".into(), status(1.1 * GIB, true)),
            ("b".into(), "Studio".into(), status(2.4 * GIB, true)),
            ("c".into(), "Laptop".into(), status(0.5 * GIB, false)),
            ("d".into(), "Dev".into(), Json::Null),
        ]);
        let labels: Vec<&str> = rows.iter().map(|r| r["label"].as_str().unwrap()).collect();
        assert_eq!(labels, ["Studio", "Office Mac"]);
        assert_eq!(rows[0]["size"], "2.4 GiB");
    }

    #[test]
    fn a_failed_reclaim_keeps_its_row() {
        let mut failed = status(0.0, false);
        failed["reclaimFailure"] = json!("Another program kept the store open.");
        let rows = rows(&[("a".into(), "Studio".into(), failed)]);
        assert_eq!(rows[0]["failure"], "Another program kept the store open.");
    }

    #[test]
    fn offline_is_a_minute_per_two_gib() {
        assert_eq!(offline_minutes(0.0), 1);
        assert_eq!(offline_minutes(4.5 * GIB), 3);
    }
}
