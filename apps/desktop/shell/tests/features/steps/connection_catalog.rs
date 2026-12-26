//! Saved environments (the `savedEnvironments` controller and its
//! EnvironmentCatalog) in features/connections/connection-health.feature,
//! after desktop-qt's ConnectionCatalogSteps: records and credentials that
//! have gone, a damaged record file, and a keyring that refuses. And a
//! saved environment that is also a member of the shell's own MC's cluster
//! (features/connections/cluster.feature, #1756). And pairing with a machine
//! whose certificate is not trusted (features/connections/pairing.feature).
//!
//! The saved environment is "studio", served by a FakeMc of its own
//! (World::other_mc); the World's keyring is a MemorySecretStore
//! (World::secrets).

use std::io::Write;
use std::net::TcpStream;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use hal_c2_mc::Phase;
use hal_c2_mc::pairing::{Outcome as Paid, Pairing};
use hal_c2_shell::controllers::saved_environments::SavedEnvironments;
use hal_c2_shell::controllers::threads::ThreadStore;
use hal_c2_shell::saved_environments::SavedEnvironment;
use serde_json::{Map, Value, json};

use crate::harness::{Outcome, Q, Steps, show, text};
use crate::world::World;
use crate::{expect, fail};

#[path = "../../../../mc/tests/tls_mc/mod.rs"]
mod tls_mc;

pub const STUDIO: &str = "studio";
const STUDIO_SESSION: &str = "studio-session";
const DAMAGED: &str = r#"{"version": 1, "environments": [{"id": "studio", "label": "Stu"#;

/// The other environment's MC, "Studio".
fn studio(world: &mut World) -> &mut crate::fake_mc::FakeMc {
    world.other_mc("mc-studio", |mc| {
        mc.environment_id = STUDIO.into();
        mc.label = "Studio".into();
    })
}

fn studio_origin(world: &mut World) -> String {
    studio(world).origin()
}

/// Answers a raw request with `body`, as JSON.
fn respond(mut stream: TcpStream, status: u16, body: &Value) {
    let body = body.to_string();
    let head = format!(
        "HTTP/1.1 {status} {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        if status < 300 { "OK" } else { "Refused" },
        body.len()
    );
    let _ = stream.write_all(head.as_bytes());
    let _ = stream.write_all(body.as_bytes());
}

/// What studio's own connection says of itself.
fn studio_phase(world: &World) -> Option<Phase> {
    world
        .with::<SavedEnvironments, _>(|c, _| c.link(STUDIO).map(|l| l.status().phase))
        .ok()
        .flatten()
}

fn wait_for_state(world: &mut World, id: &str, state: &str) -> Outcome {
    world.wait_for_with(
        |w| state_of(w, id) == state,
        |w| format!("{id} to be {state}; saved environments are {}", describe(w)),
    )
}

/// Saved as pairing saves it, and connected.
fn save_studio(world: &mut World) -> Outcome {
    let origin = studio_origin(world);
    save_link(world, STUDIO, "Studio", origin, STUDIO_SESSION)
}

/// A link to the MC at `origin` saved as `id`, connected and heard.
pub fn save_link(
    world: &mut World,
    id: &str,
    label: &str,
    origin: String,
    session: &str,
) -> Outcome {
    let saved = world.with::<SavedEnvironments, _>(|c, engine| {
        c.save(
            engine,
            SavedEnvironment {
                id: id.into(),
                label: label.into(),
                origin,
                expires_at: String::new(),
            },
            session,
        )
    })?;
    if let Err(refused) = saved {
        fail!("{id} could not be saved: {refused}");
    }
    world.pump()?;
    wait_for_state(world, id, "connected")?;
    world.wait_for_with(
        |w| {
            w.with::<SavedEnvironments, _>(|_, engine| {
                hal_c2_shell::store::with(engine, |s| s.link_serving(id).is_some())
            })
            .unwrap_or(false)
        },
        |w| {
            format!(
                "the shell to hear {id}; saved environments are {}",
                describe(w)
            )
        },
    )
}

/// The shell's connections before the scenario reconnected it.
#[derive(Default)]
struct Before(usize);

fn record_file(world: &World) -> PathBuf {
    world
        .home_dir()
        .join("data")
        .join("saved-environments.json")
}

fn listed(world: &World) -> Vec<Value> {
    world.state("savedEnvironments")["environments"]
        .as_array()
        .cloned()
        .unwrap_or_default()
}

fn describe(world: &World) -> String {
    show(&world.state("savedEnvironments"))
}

fn state_of(world: &World, id: &str) -> String {
    listed(world)
        .iter()
        .find(|e| text(&e["id"]) == id)
        .map(|e| text(&e["state"]))
        .unwrap_or_default()
}

/// Reads the records again, as the app does when it starts.
fn read_again(world: &mut World) -> Outcome {
    world.with::<SavedEnvironments, _>(|c, engine| c.start(engine))?;
    world.pump()
}

/// Writes the record file as `environments`, and reads it again.
fn write_records(world: &mut World, environments: Value) -> Outcome {
    let records = json!({"version": 1, "environments": environments});
    std::fs::write(record_file(world), records.to_string())
        .map_err(|e| crate::harness::Failure(format!("cannot write the record file: {e}")))?;
    read_again(world)
}

/// Whether a saved environment is what a scenario's "the connection is
/// blocked" is about, and then that it is: blocked, and not retried.
pub fn saved_environment_blocked(world: &mut World) -> Outcome<bool> {
    if listed(world).is_empty() {
        return Ok(false);
    }
    world.wait_for_with(
        |w| state_of(w, STUDIO) == "blocked",
        |w| {
            format!(
                "studio to be blocked; saved environments are {}",
                describe(w)
            )
        },
    )?;
    Ok(true)
}

/// Every file under `dir` that holds `needle`.
fn files_holding(dir: &Path, needle: &str) -> Vec<String> {
    let mut found = Vec::new();
    let Ok(entries) = std::fs::read_dir(dir) else {
        return found;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            found.extend(files_holding(&path, needle));
        } else if std::fs::read(&path)
            .is_ok_and(|bytes| bytes.windows(needle.len()).any(|w| w == needle.as_bytes()))
        {
            found.push(path.display().to_string());
        }
    }
    found
}

/// Pairing "studio" sells its session, without the network: the exchange is
/// pairing::exchange's, the storage under test is the app's.
fn pair_studio(world: &mut World) -> Outcome {
    world.with::<SavedEnvironments, _>(|c, _| {
        c.set_exchange(Arc::new(|link, _| {
            let mut descriptor = Map::new();
            descriptor.insert("environmentId".into(), json!(STUDIO));
            descriptor.insert("label".into(), json!("Studio"));
            Pairing {
                outcome: Paid::Paired,
                origin: link.origins.first().cloned().unwrap_or_default(),
                token: STUDIO_SESSION.into(),
                descriptor,
                expires_at: None,
            }
        }));
    })?;
    let origin = studio_origin(world);
    world.dispatch(
        "savedEnvironments.pair",
        json!({"link": format!("{origin}/pair#token=studio-pairing")}),
    )?;
    world.wait_for_with(
        |w| w.state("savedEnvironments")["pairing"] == json!(false),
        |w| format!("the pairing to end; saved environments are {}", describe(w)),
    )
}

/// The machine a scenario pairs with whose certificate nothing vouches for.
#[derive(Default)]
struct Untrusted(Option<tls_mc::Machine>);

fn untrusted_machine(world: &World) -> Outcome<&tls_mc::Machine> {
    world
        .peek_part::<Untrusted>()
        .and_then(|part| part.0.as_ref())
        .ok_or_else(|| crate::harness::Failure("the scenario has no machine".into()))
}

/// A pairing link to that machine, its address typed without a scheme.
pub fn untrusted_link(world: &World) -> Outcome<String> {
    let address = untrusted_machine(world)?.address();
    Ok(format!("{address}/pair#token=one-time"))
}

/// Whether `said` is the whole of what the user should read of it, on
/// whichever surface.
pub fn expect_told_untrusted(world: &World, said: &str) -> Outcome {
    let address = untrusted_machine(world)?.address();
    let wanted = format!(
        "The certificate at {address} is not trusted on this device, so pairing stopped. \
         To pair without encryption, write the address out as http://{address}."
    );
    expect!(said == wanted, "the user was told \"{said}\"");
    Ok(())
}

/// Studio's threads, as both its own MC and the cluster list them.
const STUDIO_THREADS: &[(&str, &str)] = &[("t-sketches", "Sketches"), ("t-plans", "Plans")];

fn studio_thread(id: &str, title: &str, updated: &str) -> Value {
    json!({"id": id, "title": title, "projectId": "p-studio",
           "createdAt": "2026-09-23T09:00:00Z", "updatedAt": updated})
}

/// The threads of studio the sidebar lists.
fn studio_listed(world: &World) -> Vec<String> {
    let sidebar = world.state("sidebar");
    let mut listed: Vec<String> = ["pinned", "active", "snoozed", "settled"]
        .iter()
        .flat_map(|section| sidebar[*section].as_array().cloned().unwrap_or_default())
        .filter(|row| row["environmentId"] == json!(STUDIO))
        .filter_map(|row| row["title"].as_str().map(str::to_owned))
        .collect();
    listed.sort();
    listed
}

/// The open timeline's row count when the message was sent.
#[derive(Default)]
struct RowsBeforeMessage(usize);

fn both_studio_threads_listed(world: &mut World) -> Outcome {
    world.sync()?;
    world.wait_for_with(
        |w| studio_listed(w) == ["Plans", "Sketches"],
        |w| {
            format!(
                "both of Studio's threads; the sidebar lists {:?}",
                studio_listed(w)
            )
        },
    )
}

pub fn register(steps: &mut Steps) {
    // connections/cluster.feature (#1756): Studio is a member of the shell's
    // own MC's cluster and a saved environment of its own.
    steps.step(
        &format!("the app's MC lists the cluster member {Q} with two threads"),
        |world, _, _| {
            let studio = studio(world);
            for (id, title) in STUDIO_THREADS {
                studio.threads.insert(
                    (*id).into(),
                    studio_thread(id, title, "2026-09-23T09:00:00Z"),
                );
            }
            if world.mc.connections.is_empty() {
                world.connect()?;
            }
            for (id, title) in STUDIO_THREADS {
                world.mc.send_peer_row(
                    STUDIO,
                    id,
                    &studio_thread(id, title, "2026-09-23T09:00:00Z"),
                );
            }
            world.mc.peer_labels.insert(STUDIO.into(), "Studio".into());
            world.mc.join("mc-studio", STUDIO);
            both_studio_threads_listed(world)
        },
    );
    steps.step(
        &format!("{Q} is also saved as an environment of its own, which spoke for it last"),
        |world, _, _| {
            save_studio(world)?;
            world.wait_for_with(
                |w| {
                    w.with::<SavedEnvironments, _>(|_, engine| {
                        hal_c2_shell::store::with(engine, |s| s.link_of("mc-studio"))
                    })
                    .ok()
                    .flatten()
                    .as_deref()
                        == Some(STUDIO)
                },
                |w| {
                    format!(
                        "Studio's link to speak for it; saved environments are {}",
                        describe(w)
                    )
                },
            )
        },
    );
    steps.step(
        &format!("the user removes the saved environment {Q}"),
        |world, _, _| {
            world
                .with::<SavedEnvironments, _>(|c, engine| c.remove(engine, STUDIO))?
                .map_err(crate::harness::Failure)?;
            world.pump()
        },
    );
    steps.step(
        &format!("the user has Studio's thread {Q} open"),
        |world, c, _| {
            let key = format!("{STUDIO}:{}", c[0]);
            world.with::<ThreadStore, _>(move |s, engine| s.open(engine, &key))?;
            world.wait_for("the thread to be followed on Studio's link", |w| {
                w.others.iter().any(|mc| {
                    mc.name == "mc-studio" && !crate::steps::stream::followers(mc, &c[0]).is_empty()
                })
            })
        },
    );
    // Its subscription was bound to the closed link: the timeline would go
    // silent while the sidebar still lists the thread.
    steps.step(
        &format!("the open thread {Q} is followed through the app's MC"),
        |world, c, _| {
            let thread = c[0].clone();
            world.wait_for("the app's MC to follow the open thread", |w| {
                !crate::steps::stream::followers(&w.mc, &thread).is_empty()
            })
        },
    );
    // The stream the app's MC answered after the removal carries the
    // thread's next change to the open timeline.
    steps.step(
        &format!("a message arrives on the open thread {Q} through the app's MC"),
        |world, c, _| {
            // The thread may already show rows: remember how many, so the
            // next step waits for the message's own row.
            let before = crate::steps::stream::row_count(world).unwrap_or(0);
            world.part::<RowsBeforeMessage>().0 = before;
            world.mc.part::<crate::steps::stream::FakeStreams>().thread = c[0].clone();
            crate::steps::stream::start_running(world).map(|_| ())
        },
    );
    steps.step("the open timeline shows the message", |world, _, _| {
        let before = world.part::<RowsBeforeMessage>().0;
        world.wait_for_with(
            move |w| crate::steps::stream::row_count(w).is_ok_and(|n| n > before),
            move |w| {
                format!(
                    "the open timeline to grow past its {before} rows with the message; {}",
                    crate::steps::stream::describe(w)
                )
            },
        )
    });
    steps.step(
        "both of Studio's threads are still listed",
        |world, _, _| both_studio_threads_listed(world),
    );
    steps.step(
        "one of Studio's threads changes through the app's MC",
        |world, _, _| {
            let (id, title) = STUDIO_THREADS[0];
            world.mc.send_peer_row(
                STUDIO,
                id,
                &studio_thread(id, title, "2026-09-23T10:00:00Z"),
            );
            world.sync()
        },
    );

    // Only the environment with the bad credential stops.
    steps.step("two paired environments", |world, _, _| {
        world.wait_for("the first environment to be connected", |w| {
            w.client().is_ready()
        })?;
        save_studio(world)
    });
    steps.step("one of them revoked this client", |world, _, _| {
        // Studio turns its session away, the socket and its ticket alike (router.ex).
        let refuse = |_: &mut crate::fake_mc::FakeMc, stream: TcpStream, _: &str| {
            let refusal =
                json!({"_tag": "EnvironmentAuthInvalidError", "reason": "invalid_credential"});
            respond(stream, 401, &refusal);
            Ok(())
        };
        let mc = studio(world);
        mc.on_raw(&format!("/ws?token={STUDIO_SESSION}"), refuse);
        mc.on_raw("/api/auth/websocket-ticket", refuse);
        Ok(())
    });
    steps.step("the client connects to both", |world, _, _| {
        let before = world.mc.connections.len();
        world.part::<Before>().0 = before;
        world.client().reconnect();
        let link = world.with::<SavedEnvironments, _>(|c, _| c.link(STUDIO))?;
        let Some(link) = link else {
            fail!(
                "studio has no connection; saved environments are {}",
                describe(world)
            );
        };
        link.reconnect();
        world.pump()?;
        wait_for_state(world, STUDIO, "refused")?;
        world.wait_for("the first environment to connect again", |w| {
            let before = w.peek_part::<Before>().map_or(0, |b| b.0);
            w.client().is_ready() && w.mc.connections.len() > before
        })
    });
    steps.step("the other environment stays connected", |world, _, _| {
        // What the shell says of it follows its connection.
        world.wait_for_with(
            |w| w.state("connection")["phase"] == json!("connected"),
            |w| {
                format!(
                    "the shell to say the first environment is connected; it says {}",
                    show(&w.state("connection"))
                )
            },
        )?;
        let first = world.client().status();
        expect!(
            world.client().is_ready() && first.phase == Phase::Ready,
            "the first environment is {:?} ({})",
            first.phase,
            first.failure_message
        );
        // Studio stopped on its own: it waits for the user to pair again.
        expect!(
            state_of(world, STUDIO) == "refused" && studio_phase(world) == Some(Phase::Refused),
            "saved environments are {}",
            describe(world)
        );
        Ok(())
    });

    // A saved environment whose record or credential has gone.
    steps.step(
        &format!("{Q} is saved but (its connection record is gone|its credential is gone)"),
        |world, c, _| {
            let id = c[0].clone();
            if c[1].contains("record") {
                // Listed, with nothing to say where it is.
                world
                    .secrets
                    .secrets
                    .borrow_mut()
                    .insert(id.clone(), STUDIO_SESSION.into());
                write_records(world, json!([{"id": id, "label": "Studio"}]))
            } else {
                world.secrets.secrets.borrow_mut().remove(&id);
                let origin = studio_origin(world);
                write_records(
                    world,
                    json!([{"id": id, "label": "Studio", "origin": origin}]),
                )
            }
        },
    );

    // A damaged record of saved environments.
    steps.step(
        "the desktop app's record of saved environments is damaged",
        |world, _, _| {
            // Cut off as a crash mid-write leaves it, while the app was closed.
            let path = record_file(world);
            world.quit()?;
            std::fs::write(&path, DAMAGED)
                .map_err(|e| crate::harness::Failure(format!("cannot write {path:?}: {e}")))?;
            Ok(())
        },
    );
    steps.step(
        "the app starts with no saved environments",
        |world, _, _| {
            // "the app starts" is desktop_update's.
            world.wait_for_with(
                |w| !w.state("savedEnvironments").is_null(),
                |_| "the saved environments to be read".into(),
            )?;
            let none = world.with::<SavedEnvironments, _>(|c, _| {
                c.catalog().is_some_and(|c| c.environments().is_empty())
            })?;
            expect!(
                listed(world).is_empty() && none,
                "saved environments are {}",
                describe(world)
            );
            // And the record file in its place is one it reads.
            let records: Value = std::fs::read_to_string(record_file(world))
                .ok()
                .and_then(|t| serde_json::from_str(&t).ok())
                .unwrap_or_default();
            expect!(
                records["version"] == json!(1) && records["environments"] == json!([]),
                "the record file is now {}",
                show(&records)
            );
            Ok(())
        },
    );
    steps.step(
        "the damaged record is kept apart so it can be inspected",
        |world, _, _| {
            let aside = text(&world.state("savedEnvironments")["damaged"]);
            let path = PathBuf::from(&aside);
            let kept = std::fs::read_to_string(&path).unwrap_or_default();
            expect!(
                !aside.is_empty()
                    && path.parent() == record_file(world).parent()
                    && kept == DAMAGED,
                "the damaged record was kept as \"{aside}\"; saved environments are {}",
                describe(world)
            );
            Ok(())
        },
    );
    steps.step(
        "the user can pair again without clearing anything by hand",
        |world, _, _| {
            pair_studio(world)?;
            let saved = world.secrets.secrets.borrow().get(STUDIO).cloned();
            expect!(
                listed(world).len() == 1 && saved.as_deref() == Some(STUDIO_SESSION),
                "saved environments are {}",
                describe(world)
            );
            wait_for_state(world, STUDIO, "connected")
        },
    );

    // A certificate nothing vouches for, through the app's own exchange. The
    // phone pairs and says so on its pairing screen (its phone/pairing.rs).
    steps.step(
        "a machine that answers HTTPS with a certificate this device does not trust, and plain HTTP",
        |world, _, _| {
            world.part::<Untrusted>().0 = Some(tls_mc::Machine::start(tls_mc::Greeted::SelfSigned));
            Ok(())
        },
    );
    steps.step(
        "the user pairs with its address typed without a scheme",
        |world, _, _| {
            let link = untrusted_link(world)?;
            world.dispatch("savedEnvironments.pair", json!({"link": link}))?;
            world.wait_for_with(
                |w| w.state("savedEnvironments")["pairing"] == json!(false),
                |w| format!("the pairing to end; saved environments are {}", describe(w)),
            )
        },
    );
    steps.step(
        "the user is told its certificate is not trusted and how to write the address for plain HTTP",
        |world, _, _| {
            let said = text(&world.state("savedEnvironments")["error"]);
            expect_told_untrusted(world, &said)
        },
    );
    steps.step(
        "the machine was sent no request, encrypted or not",
        |world, _, _| {
            let heard = untrusted_machine(world)?.heard();
            expect!(
                heard.greetings > 0 && heard.encrypted.is_empty() && heard.plain.is_empty(),
                "the machine heard {heard:?}"
            );
            Ok(())
        },
    );
    steps.step("no environment is added", |world, _, _| {
        let none = world.with::<SavedEnvironments, _>(|c, _| {
            c.catalog().is_none_or(|c| c.environments().is_empty())
        })?;
        expect!(
            listed(world).is_empty() && none && world.secrets.secrets.borrow().is_empty(),
            "saved environments are {}",
            describe(world)
        );
        Ok(())
    });

    // A keyring that refuses.
    steps.step(
        "the system's secure storage is unavailable to the app",
        |world, _, _| {
            world.secrets.refusing.set(true);
            Ok(())
        },
    );
    steps.step("the user pairs a new environment", |world, _, _| {
        pair_studio(world)
    });
    steps.step(
        "the user is told the environment could not be saved",
        |world, _, _| {
            let error = text(&world.state("savedEnvironments")["error"]);
            expect!(
                error == "Studio could not be saved: The system's secure storage is not available.",
                "the user was told \"{error}\""
            );
            Ok(())
        },
    );
    steps.step("the environment is not listed as saved", |world, _, _| {
        let found = world.with::<SavedEnvironments, _>(|c, _| {
            c.catalog().and_then(|c| c.find(STUDIO)).is_some()
        })?;
        expect!(
            listed(world).is_empty() && !found,
            "saved environments are {}",
            describe(world)
        );
        Ok(())
    });
    steps.step(
        "its credential is not written to disk in the clear",
        |world, _, _| {
            let holding = files_holding(world.home_dir(), STUDIO_SESSION);
            let kept = world.secrets.secrets.borrow().is_empty();
            expect!(
                holding.is_empty() && kept,
                "the credential is in {}",
                if holding.is_empty() {
                    "the keyring".to_owned()
                } else {
                    holding.join(", ")
                }
            );
            Ok(())
        },
    );
}
