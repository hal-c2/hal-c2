//! Project favicons against an MC that signs each favicon URL for half an
//! hour or more, or refuses to while it is told to (the retired Qt client's
//! ProjectFaviconProp). Time passes in jumps; the renewal timer runs at each
//! deadline the model says it has. Whatever the order, a favicon URL the
//! shell shows has not run out while the MC signs, the MC is asked once per
//! renewal and no more, and each favicon carries the project's monogram and
//! colour for while it is not drawn. A project the MC says has no favicon
//! shows its monogram and is asked about again when that answer runs out, so
//! one added later shows.

use std::collections::HashMap;

use hal_c2_shell::json::Json;
use hal_c2_shell::mc::McError;
use hal_c2_shell::project::identity;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;

const AT: &str = "2026-03-01T00:00:00Z";
const CREATE_URL: &str = "assets.createUrl";
/// The wall clock at the start, in ms.
const START: i64 = 1_790_000_000_000;
/// Asked again a minute early, and again after 30s when refused.
const MARGIN_MS: i64 = 60_000;
const RETRY_MS: i64 = 30_000;
const MINUTE_MS: i64 = 60_000;
const PROJECTS: [&str; 2] = ["p1", "p2"];

#[derive(Clone, Debug)]
enum Op {
    /// Time passes, in minutes.
    Advance(i64),
    /// The MC signs for this many minutes from now on.
    SignFor(i64),
    /// The MC refuses to sign, or signs again.
    Refuse(bool),
    /// A project's checkout gets a favicon, or loses it.
    Icon(usize, bool),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => (1i64..180).prop_map(Op::Advance),
        1 => (30i64..61).prop_map(Op::SignFor),
        1 => any::<bool>().prop_map(Op::Refuse),
        1 => (0usize..2, any::<bool>()).prop_map(|(p, has)| Op::Icon(p, has)),
    ]
}

#[derive(Clone, Default)]
struct Favicon {
    /// When the URL runs out, in ms past the start.
    expires_at: i64,
    /// The asks the MC has had for it.
    asks: usize,
    /// The last ask was signed.
    served: bool,
    /// The last signed answer named an icon, not a missing one.
    drawn: bool,
}

#[derive(Clone)]
struct Model {
    now: i64,
    ttl: i64,
    refusing: bool,
    /// The projects whose checkout has a favicon.
    icons: [bool; 2],
    favicons: HashMap<&'static str, Favicon>,
}

impl Model {
    /// When the next renewal is due: a minute before the soonest URL runs out.
    fn next_due(&self) -> Option<i64> {
        self.favicons
            .values()
            .map(|f| f.expires_at - MARGIN_MS)
            .min()
    }

    /// The renewal timer at `now`: every favicon due is asked for again.
    fn renew(&mut self) {
        for (project, favicon) in PROJECTS.iter().zip([0, 1]) {
            let has = self.icons[favicon];
            let favicon = self.favicons.get_mut(project).unwrap();
            if favicon.expires_at - MARGIN_MS > self.now {
                continue;
            }
            favicon.asks += 1;
            favicon.served = !self.refusing;
            if !self.refusing {
                favicon.drawn = has;
            }
            favicon.expires_at = if self.refusing {
                self.now + MARGIN_MS + RETRY_MS
            } else {
                self.now + self.ttl
            };
        }
    }
}

struct World {
    hub: Hub,
    /// The time past the start the shell has seen.
    now: i64,
    ttl: i64,
    refusing: bool,
    icons: [bool; 2],
    signed: usize,
    /// The URL last signed, by project.
    latest: HashMap<String, String>,
    /// When each URL runs out, in ms past the start.
    expiries: HashMap<String, i64>,
}

impl World {
    /// A shell whose favicons were all signed for `ttl` as it started.
    fn new(ttl: i64, icons: [bool; 2]) -> World {
        let hub = Hub::clustered();
        hub.engine.set_wall_clock_origin(Some(START as f64));
        hub.mc.set_ready(&hub.engine, true);
        let rows: Vec<Json> = PROJECTS
            .iter()
            .map(|id| {
                json!(["a", id, "project", {
                    "id": id, "title": id, "workspaceRoot": format!("/work/{id}"),
                    "createdAt": AT, "updatedAt": AT}])
            })
            .collect();
        hub.mc.frame(
            &hub.engine,
            "shell",
            "",
            json!({"t": "shell", "mcs": [
                {"mc": "a", "online": true, "epoch": "e", "rev": 1,
                    "environment": {"environmentId": "env-1", "label": "Laptop"}}],
                "rows": rows}),
        );
        let mut world = World {
            hub,
            now: 0,
            ttl,
            refusing: false,
            icons,
            signed: 0,
            latest: HashMap::new(),
            expiries: HashMap::new(),
        };
        world.answer();
        world
    }

    /// Answers every ask the MC has had, signing or refusing as told.
    fn answer(&mut self) {
        while let Some(index) = self.hub.mc.pending(CREATE_URL) {
            let payload = self.hub.mc.calls.borrow()[index].2.clone();
            let project = payload["resource"]["cwd"]
                .as_str()
                .unwrap()
                .rsplit('/')
                .next()
                .unwrap()
                .to_owned();
            if self.refusing {
                self.hub.mc.reply(
                    &self.hub.engine,
                    index,
                    Err(McError::new("The MC is busy.")),
                );
                continue;
            }
            self.signed += 1;
            let has = self.icons[PROJECTS.iter().position(|p| *p == project).unwrap()];
            let file = if has {
                "v1-favicon.svg"
            } else {
                "project-favicon-missing"
            };
            let relative = format!("/api/assets/token-{}/{file}", self.signed);
            self.latest.insert(project, relative.clone());
            self.expiries.insert(relative.clone(), self.now + self.ttl);
            self.hub.mc.reply(
                &self.hub.engine,
                index,
                Ok(json!({"relativeUrl": relative, "expiresAt": (START + self.now + self.ttl) as f64})),
            );
        }
    }

    fn asks(&self, project: &str) -> usize {
        let cwd = format!("/work/{project}");
        self.hub
            .mc
            .calls
            .borrow()
            .iter()
            .filter(|(_, method, payload)| {
                method == CREATE_URL && payload["resource"]["cwd"] == cwd
            })
            .count()
    }

    fn icon(&self, project: &str) -> Json {
        self.hub.published("projectIcons")[format!("env-1:{project}")].clone()
    }

    /// Time passes by `ms`, the engine's timers running as they fall due.
    fn pass(&mut self, ms: i64) {
        if ms > 0 {
            self.hub.advance(ms as u64);
        }
        self.now += ms;
    }

    fn check(&self, model: &Model) -> Result<(), TestCaseError> {
        for project in PROJECTS {
            let favicon = &model.favicons[project];
            prop_assert_eq!(self.asks(project), favicon.asks, "asks of {}", project);
            let icon = self.icon(project);
            if favicon.drawn {
                let url = icon["url"].as_str().unwrap_or_default().to_owned();
                // A refused renewal keeps the last URL showing until the MC signs again.
                let latest = self.latest.get(project).cloned().unwrap_or_default();
                prop_assert!(
                    !latest.is_empty() && url.ends_with(&latest),
                    "{project} shows {url}, last signed {latest}"
                );
                if favicon.served {
                    prop_assert!(
                        self.expiries[&latest] > self.now,
                        "{project}'s {latest} ran out"
                    );
                }
            } else {
                prop_assert_eq!(icon["kind"].as_str(), Some("monogram"), "{}", project);
            }
            // Until the image loads, or if it cannot, the project's own
            // monogram shows in its colour.
            let automatic = identity::derive(project);
            prop_assert_eq!(icon["text"].as_str(), Some(automatic.monogram.as_str()));
            prop_assert_eq!(
                icon["tint"].as_str(),
                Some(identity::tint(&automatic.color))
            );
        }
        Ok(())
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 64, ..ProptestConfig::default() })]

    #[test]
    fn a_shown_favicon_url_never_runs_out_while_the_mc_signs_and_each_renewal_asks_once(
        first_ttl in 30i64..61,
        icons in any::<[bool; 2]>(),
        ops in prop::collection::vec(op(), 1..30),
    ) {
        let mut world = World::new(first_ttl * MINUTE_MS, icons);
        let mut model = Model {
            now: 0,
            ttl: first_ttl * MINUTE_MS,
            refusing: false,
            icons,
            favicons: PROJECTS
                .iter()
                .zip(icons)
                .map(|(p, drawn)| (*p, Favicon { expires_at: first_ttl * MINUTE_MS, asks: 1, served: true, drawn }))
                .collect(),
        };
        world.check(&model)?;
        for op in ops {
            match op {
                Op::SignFor(minutes) => {
                    model.ttl = minutes * MINUTE_MS;
                    world.ttl = minutes * MINUTE_MS;
                }
                Op::Refuse(refusing) => {
                    model.refusing = refusing;
                    world.refusing = refusing;
                }
                Op::Icon(project, has) => {
                    model.icons[project] = has;
                    world.icons[project] = has;
                }
                Op::Advance(minutes) => {
                    let until = model.now + minutes * MINUTE_MS;
                    while let Some(due) = model.next_due() {
                        if due > until {
                            break;
                        }
                        let at = model.now.max(due);
                        world.pass(at - model.now);
                        model.now = at;
                        model.renew();
                        world.answer();
                        world.check(&model)?;
                    }
                    // Nothing is due between deadlines: time passing asks for nothing.
                    world.pass(until - model.now);
                    model.now = until;
                    world.answer();
                    world.check(&model)?;
                }
            }
        }
    }
}
