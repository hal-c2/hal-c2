//! The composer's model picker follows the route's environment: the shell's
//! own MC's thread offers its models, a cluster member's thread the
//! member's, and while the member is down, the models it reported last
//! (features/connections/connection-health.feature, "A new task offline
//! still offers the models the environment last reported"). The user goes
//! between a thread of each; the member drops and comes back; either MC
//! lists other models. A route to a member that is down watches nothing, as
//! the route before it may not have, so nothing arrives to say the picker's
//! catalogue changed: the picker has to follow the route itself.

use hal_c2_shell::controllers::workspace;
use hal_c2_shell::json::Json;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;

const OWN: &str = "env-1";
const MEMBER: &str = "env-c";
const AT: &str = "2026-12-12T08:00:00Z";

#[derive(Clone, Copy, Debug, PartialEq)]
enum Route {
    Own,
    Member,
}

#[derive(Clone, Debug)]
enum Op {
    Open(Route),
    /// The member drops, or comes back.
    Member(bool),
    /// The shell's own MC lists other models.
    OwnModels(u8),
    /// The member lists other models; only a shell following its config
    /// hears them.
    MemberModels(u8),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        4 => prop_oneof![Just(Route::Own), Just(Route::Member)].prop_map(Op::Open),
        3 => any::<bool>().prop_map(Op::Member),
        1 => (0u8..3).prop_map(Op::OwnModels),
        2 => (0u8..3).prop_map(Op::MemberModels),
    ]
}

fn names(environment: &str, version: u8) -> Vec<String> {
    vec![format!("{environment} model {version}")]
}

fn providers(environment: &str, version: u8) -> Json {
    let models: Vec<Json> = names(environment, version)
        .into_iter()
        .enumerate()
        .map(|(n, name)| json!({"slug": format!("m{n}"), "name": name}))
        .collect();
    json!([{"instanceId": "codex", "driver": "codex", "displayName": "Codex",
        "enabled": true, "installed": true, "status": "ready", "models": models}])
}

fn sorted(mut names: Vec<String>) -> Vec<String> {
    names.sort();
    names
}

struct Model {
    route: Route,
    online: bool,
    own: u8,
    member: u8,
    /// What the shell last heard the member list.
    heard: Option<u8>,
}

struct World {
    hub: Hub,
    model: Model,
}

impl World {
    fn new() -> World {
        let hub = Hub::clustered();
        hub.mc.set_ready(&hub.engine, true);
        let world = World {
            hub,
            model: Model {
                route: Route::Own,
                online: true,
                own: 0,
                member: 0,
                heard: None,
            },
        };
        world.hub.mc.frame(
            &world.hub.engine,
            "shell",
            "",
            json!({"t": "shell",
            "mcs": [
                {"mc": "a", "online": true, "epoch": "e", "rev": 1,
                 "environment": {"environmentId": OWN}},
                {"mc": "mc-c", "online": true, "epoch": "e", "rev": 1,
                 "environment": {"environmentId": MEMBER}},
            ],
            "rows": [
                ["a", "p1", "project", {"id": "p1", "title": "p1", "workspaceRoot": "/w/p",
                    "createdAt": AT, "updatedAt": AT}],
                ["a", "t1", "thread", {"id": "t1", "title": "t1", "projectId": "p1",
                    "createdAt": AT, "updatedAt": AT}],
                ["mc-c", "ops", "project", {"id": "ops", "title": "ops",
                    "workspaceRoot": "/w/ops", "createdAt": AT, "updatedAt": AT}],
                ["mc-c", "t7", "thread", {"id": "t7", "title": "t7", "projectId": "ops",
                    "createdAt": AT, "updatedAt": AT}],
            ]}),
        );
        world.own_config();
        world.open(Route::Own);
        world
    }

    /// The shell's own MC's config to its followers.
    fn own_config(&self) {
        let config = json!({"t": "config",
            "config": {"settings": {}, "providers": providers(OWN, self.model.own)}});
        self.hub.mc.frame_where(
            &self.hub.engine,
            |shape| {
                shape.get("type").and_then(Json::as_str) == Some("config")
                    && shape.get("environment").and_then(Json::as_str) != Some(MEMBER)
            },
            config,
        );
    }

    /// The member's config to whoever follows it, as its MC answers a new
    /// follower: none while it is down. Usage and Settings follow it too;
    /// the picker's config is the route's, followed while the route is there.
    fn member_config(&mut self) {
        if !self.model.online {
            return;
        }
        let config = json!({"t": "config",
            "config": {"settings": {}, "providers": providers(MEMBER, self.model.member)}});
        self.hub
            .mc
            .frame(&self.hub.engine, "config", MEMBER, config);
        if self.model.route == Route::Member {
            self.model.heard = Some(self.model.member);
        }
    }

    fn open(&self, route: Route) {
        let key = match route {
            Route::Own => format!("{OWN}:t1"),
            Route::Member => format!("{MEMBER}:t7"),
        };
        self.hub.dispatch("thread.open", json!({"key": key}));
    }

    fn step(&mut self, op: &Op) -> Result<(), TestCaseError> {
        match op {
            Op::Open(route) => {
                self.model.route = *route;
                self.open(*route);
            }
            Op::Member(online) => {
                self.model.online = *online;
                self.hub.mc.frame(
                    &self.hub.engine,
                    "shell",
                    "",
                    json!({"t": "shell.mc", "mc": "mc-c", "online": online, "trying": true}),
                );
            }
            Op::OwnModels(version) => {
                self.model.own = *version;
                self.own_config();
            }
            Op::MemberModels(version) => self.model.member = *version,
        }
        self.member_config();
        self.check()
    }

    fn offered(&self) -> Vec<String> {
        sorted(
            self.hub.published("modelPicker")["instances"]
                .as_array()
                .into_iter()
                .flatten()
                .flat_map(|i| i["models"].as_array().cloned().unwrap_or_default())
                .filter_map(|m| m["name"].as_str().map(str::to_owned))
                .collect(),
        )
    }

    fn check(&self) -> Result<(), TestCaseError> {
        let m = &self.model;
        let expected = match m.route {
            Route::Own => names(OWN, m.own),
            Route::Member if m.online => names(MEMBER, m.member),
            Route::Member => m.heard.map(|v| names(MEMBER, v)).unwrap_or_default(),
        };
        prop_assert_eq!(self.offered(), sorted(expected));
        // What the picker offers is what the route's config says now.
        let config = workspace::environment_config(&self.hub.engine);
        let said: Vec<String> = config
            .get("providers")
            .and_then(Json::as_array)
            .into_iter()
            .flatten()
            .flat_map(|p| p["models"].as_array().cloned().unwrap_or_default())
            .filter_map(|m| m["name"].as_str().map(str::to_owned))
            .collect();
        prop_assert_eq!(self.offered(), sorted(said));
        Ok(())
    }
}

/// The order the feature run hit: the member's models heard, the member
/// down, the user on a thread of the shell's own MC, then on the member's.
#[test]
fn a_thread_on_a_member_that_is_down_offers_the_models_it_reported_last() {
    let mut world = World::new();
    for op in [
        Op::Open(Route::Member),
        Op::Member(false),
        Op::Open(Route::Own),
        Op::Open(Route::Member),
        Op::Open(Route::Own),
    ] {
        world.step(&op).unwrap();
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(64))]

    #[test]
    fn the_picker_offers_the_models_of_the_routes_environment(
        ops in proptest::collection::vec(op(), 1..30),
    ) {
        let mut world = World::new();
        for op in &ops {
            world.step(op)?;
        }
    }
}
