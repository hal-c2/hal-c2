//! The phone's side of connection health (features/connections/), as
//! mobile-qt's ConnectionHealthSteps: what a long stay in the background
//! does to the connection.

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::{Duration, Instant};

use hal_c2_mc::{PROTOCOL, Phase};
use hal_c2_mobile::resume::ResumeConnection;
use ljos::prelude::Value;

use crate::harness::{Outcome, Steps, show};
use crate::phone::notifications::{background, foreground};
use crate::phone::offline::{open_connection_notice, past_grace};
use crate::phone::pairing::{await_popup, pair_with_environment};
use crate::phone::thread::be_in_thread;
use crate::phone::{Phone, PhoneWorld};
use crate::steps::connection_health::set_protocol;
use crate::world::World;
use crate::{expect, fail};

/// The bar's height (MobileBar).
const BAR: f64 = 52.0;

/// What the scenario watches.
#[derive(Default)]
struct Away {
    connections_before: usize,
    /// Each connection check's verdict since the app went away.
    checks: Rc<RefCell<Vec<bool>>>,
    /// When the first check since the app came back failed.
    failed_at: Rc<Cell<Option<Instant>>>,
    /// When the app came back to the foreground.
    foreground_at: Option<Instant>,
    /// Whether the checks are heard.
    hearing: bool,
    /// Every detail the shell published on the connection while watching.
    details: Rc<RefCell<Vec<String>>>,
    watching: Rc<Cell<bool>>,
}

/// Hears each connection check from here on, once.
fn hear_checks(world: &mut World) {
    if world.part::<Away>().hearing {
        return;
    }
    world.part::<Away>().hearing = true;
    let checks = world.part::<Away>().checks.clone();
    let failed_at = world.part::<Away>().failed_at.clone();
    world.client().on_checked(move |alive| {
        checks.borrow_mut().push(alive);
        if !alive && failed_at.get().is_none() {
            failed_at.set(Some(Instant::now()));
        }
    });
}

pub fn register(steps: &mut Steps) {
    register_lost(steps);
    // A long suspension: the socket the system froze is not waited on.
    steps.surface_step("the app was suspended for a long time", |world, _, _| {
        let now = Rc::new(Cell::new(0_i64));
        let clock = now.clone();
        let threshold = world.with::<ResumeConnection, _>(|resume, _| {
            resume.set_clock(move || clock.get());
            resume.threshold()
        })?;
        hear_checks(world);
        world.part::<Away>().checks.borrow_mut().clear();
        world.part::<Away>().connections_before = world.mc.connections.len();
        background(world)?;
        // A minute away, much longer than the stay a phone replaces its
        // connection after.
        now.set(now.get() + 60_000);
        expect!(
            now.get() >= threshold && threshold == 10_000,
            "the phone replaces its connection after {threshold} ms away"
        );
        Ok(())
    });

    steps.surface_step("it comes to the foreground", |world, _, _| {
        foreground(world)
    });

    steps.surface_step(
        "the client opens a new connection without waiting for the old one to fail",
        |world, _, _| {
            let before = world.part::<Away>().connections_before;
            world.wait_for_with(
                move |w| {
                    w.mc.connections.len() > before && w.state("connection")["phase"] == "connected"
                },
                move |w| {
                    format!(
                        "connection {}; there were {} and it is {}",
                        before + 1,
                        w.mc.connections.len(),
                        show(&w.state("connection"))
                    )
                },
            )?;
            // The old one never failed: it was given up on, and no check
            // timed out.
            world.sync()?;
            let failed_check = world.part::<Away>().checks.borrow().contains(&false);
            expect!(
                world.mc.connections.len() == before + 1 && !failed_check,
                "{} connections, a failed check {failed_check}; the connection is {}",
                world.mc.connections.len(),
                show(&world.state("connection"))
            );
            Ok(())
        },
    );

    // The phone's short check: a phone back in the foreground learns
    // soon whether its connection survived.
    steps.surface_step("the phone's app comes to the foreground", |world, _, _| {
        hear_checks(world);
        let away = world.part::<Away>();
        away.checks.borrow_mut().clear();
        away.details.borrow_mut().clear();
        let (details, watching) = (away.details.clone(), away.watching.clone());
        if !watching.replace(true) {
            // Every status published, not only what the connection settles
            // on: the replacement is up at once.
            let engine = world.engine();
            hal_c2_shell::bridge::Bridge::of(engine).watch(engine, "connection", move |_, said| {
                if !watching.get() {
                    return;
                }
                if let Some(detail) = said["detail"].as_str().filter(|d| !d.is_empty()) {
                    details.borrow_mut().push(detail.to_owned());
                }
            });
        }
        world.part::<Away>().connections_before = world.mc.connections.len();
        // The check waits as long as the phone set at its start, not the
        // shorter wait a dead connection's setup gives other checks.
        let waits = world.part::<Phone>().probe_timeout;
        if let Some(waits) = waits {
            world.client().set_probe_timeout(waits);
        }
        background(world)?;
        world.part::<Away>().failed_at.set(None);
        world.part::<Away>().foreground_at = Some(Instant::now());
        foreground(world)
    });
    steps.surface_step(
        "the client gives up on the check after 3 seconds",
        |world, _, _| {
            let waits = world.part::<Phone>().probe_timeout;
            expect!(
                waits == Some(Duration::from_secs(3)),
                "the phone waits {waits:?} for the check"
            );
            let live = world.client().probe_timeout();
            expect!(
                live == Duration::from_secs(3),
                "the connection's check waits {live:?}"
            );
            let checks = world.part::<Away>().checks.clone();
            world.wait_within(
                Duration::from_secs(10),
                move |_| checks.borrow().contains(&false),
                |w| {
                    format!(
                        "the check to fail; the connection is {}",
                        show(&w.state("connection"))
                    )
                },
            )?;
            // Given up on after its 3 seconds, not sooner, and well short
            // of 15.
            let away = world.part::<Away>();
            let took = away
                .foreground_at
                .zip(away.failed_at.get())
                .map(|(back, failed)| failed.saturating_duration_since(back));
            expect!(
                took.is_some_and(
                    |took| took >= Duration::from_millis(2900) && took < Duration::from_secs(10)
                ),
                "the check failed {took:?} after the app came back"
            );
            let before = world.part::<Away>().connections_before;
            world.wait_for_with(
                move |w| {
                    w.mc.connections.len() > before && w.state("connection")["phase"] == "connected"
                },
                move |w| {
                    format!(
                        "connection {}; there were {} and it is {}",
                        before + 1,
                        w.mc.connections.len(),
                        show(&w.state("connection"))
                    )
                },
            )
        },
    );
    steps.surface_step(
        "the status says the environment did not respond to a connection health check",
        |world, _, _| {
            let away = world.part::<Away>();
            away.watching.set(false);
            let details = away.details.borrow();
            expect!(
                details
                    .iter()
                    .any(|d| d.contains("did not respond to a connection health check.")),
                "the status said: {}",
                details.join(" | ")
            );
            Ok(())
        },
    );
}

// A connection that was lost, and one that never will be: the
// environment's MC moved on to another protocol (mobile-qt's
// ConnectionSteps and PairingSteps).

/// A retry later than any scenario lasts.
const LATER: Duration = Duration::from_secs(600);

#[derive(Default)]
struct Lost {
    connections: usize,
    /// What the scenario watches the size of, and where it was.
    screen: (&'static str, [f64; 4]),
}

fn screen(world: &World) -> String {
    world.texts().join(" | ")
}

fn shown_text(world: &World, object_name: &str) -> Outcome<String> {
    let item = world.item(object_name)?;
    Ok(world.text_of(item, "text"))
}

/// The phone was paired and connected, then lost the MC, and gave up
/// trying for now; its connection notice says why.
fn lose_connection(world: &mut World) -> Outcome {
    pair_with_environment(world, true)?;
    drop_connection(world)?;
    open_connection_notice(world)?;
    world.item("connectionNoticeTitle").map(drop)
}

/// The paired phone loses the MC, gives up trying for now, and says so.
pub(super) fn drop_connection(world: &mut World) -> Outcome {
    world
        .client()
        .set_retry_delays(vec![Duration::from_millis(20), LATER]);
    world.mc.stop_accepting();
    world.mc.drop_connection();
    world.wait_for_with(
        |w| {
            let status = w.client().status();
            status.phase == Phase::Retrying && status.retry_delay == LATER
        },
        |w| {
            format!(
                "the phone to give up for now; the connection is {}",
                show(&w.state("connection"))
            )
        },
    )?;
    // Its icon, once the reconnect is past its grace; its panel says why.
    past_grace(world)
}

/// Where the item named `object_name` is on the screen, and its size.
fn place_of(world: &World, object_name: &str) -> Outcome<[f64; 4]> {
    let engine = world.engine();
    let item = world.item(object_name)?;
    let Ok(Value::Point(at)) = engine.invoke_by_name(
        item,
        "mapToItem",
        &[Value::Null, Value::Real(0.0), Value::Real(0.0)],
    ) else {
        fail!("no place for {object_name}");
    };
    let number = |name| engine.read_by_name(item, name).to_number();
    Ok([at.x, at.y, number("width"), number("height")])
}

fn register_lost(steps: &mut Steps) {
    steps.surface_step(
        "the user is looking at (the thread list|a thread)",
        |world, c, _| {
            pair_with_environment(world, true)?;
            let shown = if c[0] == "a thread" {
                be_in_thread(world, "Fix checkout")?;
                "threadTimeline"
            } else {
                "threadList"
            };
            world.part::<Lost>().screen = (shown, place_of(world, shown)?);
            Ok(())
        },
    );
    steps.surface_step("the environment loses its connection", |world, _, _| {
        drop_connection(world)
    });
    steps.surface_step(
        "the user is told so without leaving (the thread list|a thread)",
        |world, c, _| {
            let notice = world.item("connectionNotice")?;
            // A thread's bar can have too many buttons for the word: then
            // the icon says it, and a tap names it.
            let shown = if c[0] == "a thread" && world.flag(notice, "bare") {
                "connectionNoticeIcon"
            } else {
                let word = world.state("connection")["status"].clone();
                expect!(
                    word == shown_text(world, "connectionNoticeStatus")?.as_str(),
                    "the notice does not say {word}; the screen says: {}",
                    screen(world)
                );
                "connectionNoticeStatus"
            };
            let (title, says) = (place_of(world, "title")?, place_of(world, shown)?);
            expect!(
                says[1] >= title[1] + title[3] && says[1] + says[3] <= BAR,
                "the title is at {title:?} and the status at {says:?}, in a bar {BAR} high"
            );
            world.touch_item(notice)?;
            world.wait_until(
                |world| {
                    world
                        .find("connectionNotice")
                        .is_some_and(|n| world.flag(n, "open"))
                },
                |world| {
                    format!(
                        "a tap to open the notice; the screen says: {}",
                        screen(world)
                    )
                },
            )?;
            let named = world.state("connection")["title"].clone();
            expect!(
                named == shown_text(world, "connectionNoticeTitle")?.as_str(),
                "the opened notice does not say {named}; the screen says: {}",
                screen(world)
            );
            Ok(())
        },
    );
    steps.surface_step(
        "(?:the thread list|a thread) is as large as before",
        |world, _, _| {
            let (shown, before) = world.part::<Lost>().screen;
            let now = place_of(world, shown)?;
            expect!(now == before, "{shown} was at {before:?} and is at {now:?}");
            Ok(())
        },
    );

    // It is back by the time the user looks, which nothing tells the phone.
    steps.surface_step("an environment has lost its connection", |world, _, _| {
        lose_connection(world)?;
        world.mc.start_accepting();
        Ok(())
    });
    steps.surface_step("the user asks to reconnect it", |world, _, _| {
        world.part::<Lost>().connections = world.mc.connections.len();
        world.touch("connectionRetry")
    });
    steps.surface_step(
        "the phone tries to connect again straight away",
        |world, _, _| {
            let before = world.part::<Lost>().connections;
            world.wait_for_with(
                move |w| w.mc.connections.len() > before,
                |w| {
                    format!(
                        "the phone to try; its next try is in {:?}",
                        w.client().status().retry_delay
                    )
                },
            )?;
            world.wait_until(
                |world| {
                    world.state("connection")["phase"] == "connected"
                        && world
                            .find("connectionNotice")
                            .is_none_or(|notice| !world.flag(notice, "visible"))
                },
                |world| format!("the connection; it is {}", show(&world.state("connection"))),
            )
        },
    );

    steps.surface_step("an environment connection has a trace id", |world, _, _| {
        lose_connection(world)?;
        let connection = world.state("connection");
        expect!(
            connection["traceId"]
                .as_str()
                .is_some_and(|id| !id.is_empty()),
            "the failed connection has no trace id: {}",
            show(&connection)
        );
        Ok(())
    });
    steps.surface_step("the user copies the trace id", |world, _, _| {
        open_connection_notice(world)?;
        world.touch("connectionCopyTraceId")
    });
    // The phone was paired with it before it moved on to another
    // protocol, and is opened again.
    steps.surface_step(
        "an environment runs a server version the app does not support",
        |world, _, _| {
            // mobile-qt's environment, unless the scenario named another.
            if world.mc.label.is_empty() {
                world.mc.label = "My MacBook".into();
            }
            pair_with_environment(world, true)?;
            world.close()?;
            set_protocol(&mut world.mc, PROTOCOL + 1);
            world.part::<Lost>().connections = world.mc.connections.len();
            world.open()
        },
    );
    steps.surface_step(
        "the user is told to use compatible versions of the app and server",
        |world, _, _| {
            // The notice says it is connecting until the MC's descriptor is
            // read.
            world.wait_for_with(
                |w| w.client().phase() == Phase::Blocked,
                |w| {
                    format!(
                        "the connection to be blocked; it is {}",
                        show(&w.state("connection"))
                    )
                },
            )?;
            open_connection_notice(world)?;
            let label = world.mc.label.clone();
            let (title, detail) = (
                shown_text(world, "connectionNoticeTitle")?,
                shown_text(world, "connectionNoticeDetail")?,
            );
            expect!(
                title == format!("This app is too old for {label}")
                    && detail == "Update HAL-C2 on this device to connect.",
                "the screen says: {}",
                screen(world)
            );
            Ok(())
        },
    );
    steps.surface_step(
        "the phone does not keep trying to sync it",
        |world, _, _| {
            expect!(
                world.state("connection")["phase"] == "blocked",
                "the connection is {}",
                show(&world.state("connection"))
            );
            // No attempt is waiting, and none was made on the MC's socket.
            let status = world.client().status();
            expect!(
                status.phase == Phase::Blocked && status.retry_delay.is_zero(),
                "the phone will try again in {:?}",
                status.retry_delay
            );
            let before = world.part::<Lost>().connections;
            expect!(
                world.mc.connections.len() == before,
                "the phone opened a connection to it"
            );
            // What it kept from before may show; none of it passes for the
            // MC's word.
            expect!(
                !hal_c2_shell::store::with(world.engine(), |store| store.synchronized()),
                "the phone takes what it holds for the environment's own"
            );
            Ok(())
        },
    );

    // Settings need the connection; beside the notice of a lost one is the
    // other way out.
    steps.surface_step(
        "the user removes it from the connection notice and confirms",
        |world, _, _| {
            open_connection_notice(world)?;
            world.touch("connectionForget")?;
            await_popup(world, "confirmDialog", true)?;
            let label = world.mc.label.clone();
            expect!(
                world
                    .texts()
                    .iter()
                    .any(|text| text.contains(&format!("Forget {label}?"))),
                "the question does not name {label}; the screen says: {}",
                screen(world)
            );
            world.touch("confirmAccept")
        },
    );
}
