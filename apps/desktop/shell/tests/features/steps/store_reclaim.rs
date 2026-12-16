//! Storage settings' reclaim notice (StoreReclaim): the store reclaim
//! scenarios of features/settings/storage.feature. Each MC of the cluster
//! answers the `storeSpace` shape with its store's status; dismissing and
//! reclaiming are its calls, so a dismissal outlives the app.

use std::collections::HashMap;

use serde_json::{Value, json};

use crate::expect;
use crate::fake_mc::FakeMc;
use crate::harness::{Outcome, Q, Steps, show};
use crate::steps::storage_settings::join_machine;
use crate::world::World;

const GIB: f64 = 1024.0 * 1024.0 * 1024.0;
const NUMBER: &str = r"([\d.]+)";

/// Each MC's store status by MC name, and the calls it took, by environment.
#[derive(Default)]
pub struct FakeStoreSpace {
    statuses: HashMap<String, Value>,
    calls: Vec<(String, String)>,
}

fn status(reclaimable: f64, mc: &str, can_reclaim: bool) -> Value {
    json!({
        "storeBytes": 4.0 * GIB,
        "reclaimableBytes": reclaimable * GIB,
        "givesSpaceBack": false,
        "suggestReclaim": reclaimable >= 1.0,
        "doctorCommand": format!("hal-c2-mc doctor --fix --store /{mc}/hal-c2.sqlite"),
        "canReclaim": can_reclaim,
    })
}

/// The MC serving `environment` ("" is this one).
fn mc_of(mc: &FakeMc, environment: &str) -> String {
    if environment.is_empty() || environment == mc.environment_id {
        return mc.name.clone();
    }
    mc.peers
        .get(environment)
        .cloned()
        .unwrap_or_else(|| environment.to_owned())
}

/// Sends `name`'s status to everyone following it.
fn publish(mc: &mut FakeMc, name: &str) {
    let status = mc
        .part::<FakeStoreSpace>()
        .statuses
        .get(name)
        .cloned()
        .unwrap_or(Value::Null);
    for id in mc.subscribers("storeSpace") {
        let shape = mc.shape_of(id);
        let of = shape["mc"]
            .as_str()
            .filter(|m| !m.is_empty())
            .unwrap_or(&mc.name);
        if of == name {
            mc.send(&json!({"t": "storeSpace", "id": id, "status": status}));
        }
    }
}

fn extension(mc: &mut FakeMc) {
    mc.on_shape("storeSpace", |mc, id, shape| {
        let name = shape["mc"]
            .as_str()
            .filter(|m| !m.is_empty())
            .map_or_else(|| mc.name.clone(), str::to_owned);
        let status = mc
            .part::<FakeStoreSpace>()
            .statuses
            .get(&name)
            .cloned()
            .unwrap_or(Value::Null);
        mc.send(&json!({"t": "storeSpace", "id": id, "status": status}));
        Ok(())
    });
    mc.on_rpc("server.dismissStoreReclaim", |mc, rpc| {
        let name = mc_of(mc, &rpc.environment);
        let space = mc.part::<FakeStoreSpace>();
        space
            .calls
            .push((rpc.environment.clone(), rpc.method.clone()));
        let status = space.statuses.get_mut(&name).map(|status| {
            status["suggestReclaim"] = json!(false);
            status.clone()
        });
        mc.reply(rpc, json!({"status": status}));
        publish(mc, &name);
        Ok(())
    });
    mc.on_rpc("server.reclaimStoreSpace", |mc, rpc| {
        mc.part::<FakeStoreSpace>()
            .calls
            .push((rpc.environment.clone(), rpc.method.clone()));
        mc.reply(rpc, json!({}));
        Ok(())
    });
}

fn set(world: &mut World, environment: &str, status: Value) {
    let name = mc_of(&world.mc, environment);
    world
        .mc
        .part::<FakeStoreSpace>()
        .statuses
        .insert(name.clone(), status);
    publish(&mut world.mc, &name);
}

fn here(world: &World) -> String {
    world.mc.environment_id.clone()
}

fn rows(world: &World) -> Vec<Value> {
    world.state("storeReclaim")["rows"]
        .as_array()
        .cloned()
        .unwrap_or_default()
}

fn labels(world: &World) -> Vec<String> {
    rows(world)
        .iter()
        .filter_map(|row| row["label"].as_str().map(str::to_owned))
        .collect()
}

fn row_of(world: &World, environment: &str) -> Option<Value> {
    rows(world)
        .into_iter()
        .find(|row| row["environmentId"] == environment || row["label"] == environment)
}

fn wait_rows(world: &mut World, count: usize) -> Outcome {
    world.sync_until_with(
        |w| rows(w).len() == count,
        |w| {
            format!(
                "{count} reclaim rows; the notice is {}",
                show(&w.state("storeReclaim"))
            )
        },
    )
}

fn dismiss(world: &mut World, environment: &str) -> Outcome {
    world.dispatch(
        "storeReclaim.dismiss",
        json!({"environmentId": environment}),
    )?;
    world.sync_until_with(
        |w| row_of(w, environment).is_none(),
        |w| {
            format!(
                "{environment}'s row to go; the notice is {}",
                show(&w.state("storeReclaim"))
            )
        },
    )
}

fn copies(world: &mut World, environment: &str) -> Outcome {
    let command = row_of(world, environment)
        .and_then(|row| row["command"].as_str().map(str::to_owned))
        .unwrap_or_default();
    let mc = mc_of(&world.mc, environment);
    expect!(
        command.contains(&format!("/{mc}/")),
        "{environment}'s row to name its own store; it copies {command:?}"
    );
    world.set_clipboard("");
    world.dispatch("storeReclaim.copy", json!({"environmentId": environment}))?;
    world.sync_until_with(
        |w| w.clipboard() == command,
        |w| {
            format!(
                "{command} to be copied; the clipboard holds {}",
                w.clipboard()
            )
        },
    )
}

fn open(world: &mut World) -> Outcome {
    crate::steps::storage_settings::open_storage(world)
}

pub fn register(steps: &mut Steps) {
    steps.extension(extension);

    steps.step(
        "the machine's store cannot give space back while running",
        |world, _, _| {
            let here = here(world);
            set(world, &here, status(0.0, "here", false));
            Ok(())
        },
    );
    steps.step(
        &format!("it has {NUMBER} GiB it could reclaim"),
        |world, c, _| {
            let here = here(world);
            set(
                world,
                &here,
                status(c[0].parse().unwrap_or(0.0), "here", false),
            );
            Ok(())
        },
    );
    steps.step(
        &format!("a notice offers to reclaim {NUMBER} GiB"),
        |world, c, _| {
            wait_rows(world, 1)?;
            let size = &rows(world)[0]["size"];
            expect!(
                *size == json!(format!("{} GiB", c[0])),
                "the notice to offer {} GiB; it offers {size}",
                c[0]
            );
            Ok(())
        },
    );
    steps.step(
        "the user can copy the doctor command that targets that machine's data",
        |world, _, _| {
            let here = here(world);
            copies(world, &here)
        },
    );
    steps.step("the user can dismiss the notice", |world, _, _| {
        let here = here(world);
        dismiss(world, &here)
    });

    steps.step(
        &format!("the machine's MC runs as a service and its store could reclaim {NUMBER} GiB"),
        |world, c, _| {
            let here = here(world);
            set(
                world,
                &here,
                status(c[0].parse().unwrap_or(0.0), "here", true),
            );
            Ok(())
        },
    );
    steps.step(
        "the user chooses to reclaim the space and confirms",
        |world, _, _| {
            open(world)?;
            wait_rows(world, 1)?;
            expect!(
                rows(world)[0]["canReclaim"] == json!(true),
                "the row to offer reclaiming; it is {}",
                show(&rows(world)[0])
            );
            let here = here(world);
            world.dispatch("storeReclaim.reclaim", json!({"environmentId": here}))
        },
    );
    steps.step(
        "the MC checks there is enough free disk, stops, repairs its store and starts again",
        |world, _, _| {
            // The MC does the rest; here it is asked to.
            world.sync_until_with(
                |w| {
                    w.mc.peek::<FakeStoreSpace>().is_some_and(|s| {
                        s.calls
                            .iter()
                            .any(|(_, method)| method == "server.reclaimStoreSpace")
                    })
                },
                |_| "the MC to be asked to reclaim its store's space".into(),
            )
        },
    );
    steps.step(
        "a repair that fails says why in storage settings",
        |world, _, _| {
            let here = here(world);
            let mut failed = status(2.7, "here", true);
            failed["reclaimFailure"] =
                json!("Another program kept the store open. Close other HAL-C2 commands on this machine, then try again.");
            set(world, &here, failed);
            world.sync_until_with(
                |w| {
                    row_of(w, &here).is_some_and(|row| {
                        row["failure"]
                            .as_str()
                            .is_some_and(|f| f.starts_with("Another program kept the store open"))
                    })
                },
                |w| {
                    format!(
                        "the failure to show; the notice is {}",
                        show(&w.state("storeReclaim"))
                    )
                },
            )
        },
    );

    steps.step(
        &format!("{Q} could reclaim {NUMBER} GiB and {Q} {NUMBER} GiB"),
        |world, c, _| {
            for (name, gib) in [(&c[0], &c[1]), (&c[2], &c[3])] {
                join_machine(world, name);
                let mc = mc_of(&world.mc, name);
                set(world, name, status(gib.parse().unwrap_or(0.0), &mc, true));
            }
            Ok(())
        },
    );
    steps.step(
        "one notice explains reclaiming space once",
        |world, _, _| {
            // One notice: one published list, explained once by its brick.
            wait_rows(world, 2)
        },
    );
    steps.step(
        &format!("it lists {Q} with {NUMBER} GiB before {Q} with {NUMBER} GiB"),
        |world, c, _| {
            let rows = rows(world);
            let listed: Vec<(Value, Value)> = rows
                .iter()
                .map(|row| (row["label"].clone(), row["size"].clone()))
                .collect();
            let wanted = vec![
                (json!(c[0]), json!(format!("{} GiB", c[1]))),
                (json!(c[2]), json!(format!("{} GiB", c[3]))),
            ];
            expect!(listed == wanted, "the rows {wanted:?}; they are {listed:?}");
            Ok(())
        },
    );
    steps.step(
        "each machine's row copies the doctor command for that machine",
        |world, _, _| {
            for label in labels(world) {
                copies(world, &label)?;
            }
            Ok(())
        },
    );

    steps.step(
        &format!("the reclaim notice lists {Q} and {Q}"),
        |world, c, _| {
            for (name, gib) in [(&c[0], 2.4), (&c[1], 1.1)] {
                join_machine(world, name);
                let mc = mc_of(&world.mc, name);
                set(world, name, status(gib, &mc, true));
            }
            open(world)?;
            wait_rows(world, 2)
        },
    );
    steps.step(
        &format!("the user dismisses the row for {Q}"),
        |world, c, _| dismiss(world, &c[0]),
    );
    steps.step(
        &format!("the reclaim notice lists only {Q}"),
        |world, c, _| {
            wait_rows(world, 1)?;
            expect!(
                labels(world) == vec![c[0].clone()],
                "only {} to be listed; the notice is {}",
                c[0],
                show(&world.state("storeReclaim"))
            );
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} stays hidden after HAL-C2 restarts"),
        |world, c, _| {
            world.restart()?;
            open(world)?;
            wait_rows(world, 1)?;
            expect!(
                !labels(world).contains(&c[0]),
                "{} to stay hidden; the notice is {}",
                c[0],
                show(&world.state("storeReclaim"))
            );
            Ok(())
        },
    );

    steps.step(
        "the machine's store has less than 1 GiB it could reclaim",
        |world, _, _| {
            let here = here(world);
            set(world, &here, status(0.6, "here", false));
            Ok(())
        },
    );
    steps.step(
        "the machine's store already gives space back while running",
        |world, _, _| {
            let here = here(world);
            let mut gives = status(0.0, "here", false);
            gives["givesSpaceBack"] = json!(true);
            set(world, &here, gives);
            Ok(())
        },
    );
    steps.step(
        "the MC runs from a dev checkout with its own dev store",
        |world, _, _| {
            // A dev store is not this MC's to reclaim: it publishes nothing.
            let here = here(world);
            set(world, &here, Value::Null);
            Ok(())
        },
    );
    steps.step("the user dismissed the notice", |world, _, _| {
        let here = here(world);
        set(world, &here, status(2.7, "here", false));
        open(world)?;
        wait_rows(world, 1)?;
        dismiss(world, &here)
    });
    steps.step("no reclaim notice is shown", |world, _, _| {
        // Every followed MC has answered by the time storage settings show.
        world.sync()?;
        wait_rows(world, 0)?;
        expect!(
            world.mc.subscribers("storeSpace").len() == 1,
            "the notice to follow this MC's store; it follows {}",
            world.mc.subscribers("storeSpace").len()
        );
        Ok(())
    });
}
