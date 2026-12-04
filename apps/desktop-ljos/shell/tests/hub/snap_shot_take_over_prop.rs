//! The take-over of the device's old Snap Shot rows as a state machine over
//! two MCs: the MC the device is on lists the plugin, the device moves
//! between the MCs, the MC that has the take-over's call (its save, then
//! its `plugins.enable`) answers it in its own time, taking it or refusing
//! it, and the retry timer fires.
//!
//! Each MC gets its full retry budget: a refusal is charged only to the MC
//! the device is on when it arrives, and a late answer from an MC the device
//! has left charges nothing and offers the take-over to the one it is on. No
//! take-over call goes to an MC the device is not on. A fill taken is
//! followed by the enable; a take-over offered again starts with the fill,
//! or with the enable on an MC that has taken the fill. The device's rows
//! stay until both steps succeed on the MC the device is on, and the next
//! listing offers a refused take-over again.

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

/// The take-over's two calls: the save filling the plugin's settings, then
/// its `plugins.enable`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Phase {
    Fill,
    Enable,
}

impl Phase {
    fn method(self) -> &'static str {
        match self {
            Phase::Fill => "plugins.saveSettings",
            Phase::Enable => "plugins.enable",
        }
    }
}

/// The take-over's call due next.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Due {
    /// Its first: the fill, or the enable on an MC that already took the
    /// fill (the controller need not send what the MC holds again).
    Start,
    /// The enable, after a fill was taken.
    Enable,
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
    /// The MC with the take-over's call out, and which call is due.
    out: Option<(usize, Due)>,
    /// The MC took the take-over's fill.
    filled: [bool; 2],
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
        self.out = Some((cur, Due::Start));
        Some(cur)
    }

    /// Whether `phase`, out on `env`, is the call the model has due there.
    fn expects(&self, env: usize, phase: Phase) -> bool {
        match (self.out, phase) {
            (Some((on, Due::Start)), Phase::Fill) => on == env,
            (Some((on, _)), Phase::Enable) => on == env && self.filled[env],
            _ => false,
        }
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

/// The MC and step of the take-over call still out, if any.
fn out(hub: &Hub) -> Option<(usize, Phase)> {
    let mut found = None;
    for (env, name) in ENVS.iter().enumerate() {
        for phase in [Phase::Fill, Phase::Enable] {
            if hub.mc.pending_on(name, phase.method()).is_some() {
                assert!(found.is_none(), "two take-over calls out");
                found = Some((env, phase));
            }
        }
    }
    found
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
                let Some((env, phase)) = out(hub) else {
                    prop_assert_eq!(model.out, None);
                    return Ok(());
                };
                // The call due, not just one on the same MC: a second fill
                // in place of the enable is the wrong call.
                prop_assert!(model.expects(env, phase), "{:?} out: {:?}", phase, model);
                model.out = None;
                let result = if ok {
                    Ok(json!(null))
                } else {
                    Err(hal_c2_shell::mc::McError::new("busy"))
                };
                hub.mc
                    .answer_on(&hub.engine, ENVS[env], phase.method(), result);
                match phase {
                    Phase::Fill if ok => model.filled[env] = true,
                    Phase::Enable if ok => model.on[env] = true,
                    _ => {}
                }
                if env != model.current {
                    // Left: nothing charged, offered where the device is.
                    model.offer()
                } else if !ok {
                    // Tried again by the timer, not at once.
                    model.refused();
                    None
                } else if phase == Phase::Fill {
                    model.out = Some((env, Due::Enable));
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
        let now = out(hub);
        prop_assert_eq!(
            now.map(|(env, _)| env),
            model.out.map(|(env, _)| env),
            "{:?}",
            model
        );
        if let Some((env, phase)) = now {
            prop_assert!(
                model.expects(env, phase),
                "{:?} out after {:?}: {:?}",
                phase,
                op,
                model
            );
        }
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
