//! The take-over of the device's old Snap Shot rows as a state machine over
//! two MCs: the MC the device is on lists the plugin, the device moves
//! between the MCs, the MC that has the take-over's call (its save, then
//! its `plugins.enable`) answers it in its own time, taking it or refusing
//! it, and the retry timer fires.
//!
//! Each MC gets its full retry budget: a refusal is charged only to the MC
//! the device is on when it arrives, and a late answer from an MC the device
//! has left charges nothing and offers the take-over to the one it is on. No
//! take-over call goes to an MC the device is not on. The device's rows stay
//! until both steps succeed on the MC the device is on, and the next listing
//! offers a refused take-over again.

use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::snap_shot::{
    chord3, document_on, list_on, portal, rig, sent_on, set, setting, snapshot_entry,
};

const ENVS: [&str; 2] = ["env-1", "env-2"];
const RETRIES: u32 = 3;
const RETRY_MS: u64 = 5_000;

#[derive(Clone, Copy, Debug)]
enum Op {
    /// The MC the device is on lists the plugin.
    List,
    /// The device moves to this MC.
    Switch(usize),
    /// The take-over's call out is answered: taken, or refused.
    Answer(bool),
    /// The retry timer's time passes.
    Fire,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        3 => Just(Op::List),
        2 => (0usize..2).prop_map(Op::Switch),
        5 => any::<bool>().prop_map(Op::Answer),
        3 => Just(Op::Fire),
    ]
}

/// What the controller should do, MC by MC.
#[derive(Debug, Default)]
struct Model {
    current: usize,
    /// Whether the MC's last listing showed the plugin turned on, if it has
    /// listed it: a listing stands while the device is on another MC.
    listed: [Option<bool>; 2],
    /// The MC turned the plugin on for the take-over.
    on: [bool; 2],
    /// The MC the retry budget is being spent on, and what it has spent.
    target: Option<usize>,
    charged: u32,
    armed: bool,
    /// The MC with the take-over's call out.
    out: Option<usize>,
    cleared: bool,
}

impl Model {
    /// The take-over is offered on the MC the device is on: the MC it went
    /// to, if it went.
    fn offer(&mut self) -> Option<usize> {
        let cur = self.current;
        let listed_on = self.listed[cur]?;
        if self.target != Some(cur) {
            self.target = Some(cur);
            self.charged = 0;
            self.armed = false;
        }
        if self.cleared || self.out.is_some() || listed_on {
            return None;
        }
        self.out = Some(cur);
        Some(cur)
    }

    fn refused(&mut self) {
        if self.charged < RETRIES {
            self.charged += 1;
            self.armed = true;
        }
    }
}

struct World {
    hub: Hub,
    model: Model,
    /// Take-over calls (filling saves and enables) made on each MC so far.
    calls: [usize; 2],
}

/// The take-over calls made on `environment`.
fn take_overs(hub: &Hub, environment: &str) -> usize {
    let fills = hub
        .mc
        .calls
        .borrow()
        .iter()
        .filter(|(env, m, payload)| {
            env == environment && m == "plugins.saveSettings" && payload["fillMissing"] == true
        })
        .count();
    fills + sent_on(hub, environment, "plugins.enable")
}

/// The MC and method of the take-over call still out, if any.
fn out(hub: &Hub) -> Option<(usize, &'static str)> {
    let methods = ["plugins.saveSettings", "plugins.enable"];
    let mut found = None;
    for (env, name) in ENVS.iter().enumerate() {
        for method in methods {
            if let Some(index) = hub.mc.pending_on(name, method) {
                assert!(found.is_none(), "two take-over calls out");
                found = Some((index, env, method));
            }
        }
    }
    found.map(|(_, env, method)| (env, method))
}

impl World {
    fn new() -> World {
        let (hub, _) = rig("snap-shot-take-over-prop", portal("hyprland"));
        set(&hub, "snapShotShortcut", chord3());
        set(&hub, "snapShotEnabled", json!(true));
        hub.mc.frame(
            &hub.engine,
            "shell",
            "",
            json!({"t": "shell", "mcs": [
                {"mc": "a", "online": true, "epoch": "e", "rev": 1,
                 "environment": {"environmentId": "env-1"}},
                {"mc": "b", "online": true, "epoch": "e", "rev": 1,
                 "environment": {"environmentId": "env-2"}},
            ], "rows": []}),
        );
        hub.advance(0);
        document_on(&hub, ENVS[0], json!({}));
        World {
            hub,
            model: Model::default(),
            calls: [0, 0],
        }
    }

    fn step(&mut self, op: Op) -> Result<(), TestCaseError> {
        let hub = &self.hub;
        let model = &mut self.model;
        let expected = match op {
            Op::List => {
                let cur = model.current;
                let entry = if model.on[cur] {
                    snapshot_entry("running", json!({"enabled": true}), true)
                } else {
                    snapshot_entry("disabled", json!({}), false)
                };
                list_on(hub, ENVS[cur], entry);
                model.listed[cur] = Some(model.on[cur]);
                model.offer()
            }
            Op::Switch(env) => {
                if env == model.current {
                    return Ok(());
                }
                *hub.mc.environment.borrow_mut() = Some(ENVS[env].into());
                hub.mc.set_ready(&hub.engine, false);
                hub.mc.set_ready(&hub.engine, true);
                hub.advance(0);
                document_on(hub, ENVS[env], json!({}));
                model.current = env;
                model.offer()
            }
            Op::Answer(ok) => {
                let Some((env, method)) = out(hub) else {
                    prop_assert_eq!(model.out, None);
                    return Ok(());
                };
                prop_assert_eq!(model.out, Some(env));
                model.out = None;
                let result = if ok {
                    Ok(json!(null))
                } else {
                    Err(hal_c2_shell::mc::McError::new("busy"))
                };
                hub.mc.answer_on(&hub.engine, ENVS[env], method, result);
                if ok && method == "plugins.enable" {
                    model.on[env] = true;
                }
                if env != model.current {
                    // Left: nothing charged, offered where the device is.
                    model.offer()
                } else if !ok {
                    // Tried again by the timer, not at once.
                    model.refused();
                    None
                } else if method == "plugins.saveSettings" {
                    model.out = Some(env);
                    Some(env)
                } else {
                    model.cleared = true;
                    model.charged = 0;
                    None
                }
            }
            Op::Fire => {
                hub.advance(RETRY_MS);
                if std::mem::take(&mut model.armed) {
                    model.offer()
                } else {
                    None
                }
            }
        };
        for (env, name) in ENVS.iter().enumerate() {
            let now = take_overs(hub, name);
            let made = now - self.calls[env];
            self.calls[env] = now;
            prop_assert_eq!(
                made,
                usize::from(expected == Some(env)),
                "take-over calls on {} after {:?} ({:?})",
                name,
                op,
                model
            );
        }
        prop_assert_eq!(out(hub).map(|(env, _)| env), model.out, "{:?}", model);
        prop_assert_eq!(
            setting(hub, "snapShotEnabled"),
            json!(!model.cleared),
            "rows after {:?}",
            op
        );
        Ok(())
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 64, ..ProptestConfig::default() })]

    #[test]
    fn each_mc_gets_its_own_take_over_retries(ops in proptest::collection::vec(op(), 1..40)) {
        let mut world = World::new();
        for op in ops {
            world.step(op)?;
        }
    }
}
