//! The phone's side of connection health (features/connections/), as
//! mobile-qt's ConnectionHealthSteps: what a long stay in the background
//! does to the connection.

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::Duration;

use hal_c2_mobile::resume::ResumeConnection;

use crate::expect;
use crate::harness::{Outcome, Steps, show};
use crate::phone::Phone;
use crate::phone::notifications::{background, foreground};
use crate::world::World;

/// What the scenario watches.
#[derive(Default)]
struct Away {
    connections_before: usize,
    /// Each connection check's verdict since the app went away.
    checks: Rc<RefCell<Vec<bool>>>,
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
    world
        .client()
        .on_checked(move |alive| checks.borrow_mut().push(alive));
}

pub fn register(steps: &mut Steps) {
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
        background(world)?;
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
            let checks = world.part::<Away>().checks.clone();
            world.wait_for_with(
                move |_| checks.borrow().contains(&false),
                |w| {
                    format!(
                        "the check to fail; the connection is {}",
                        show(&w.state("connection"))
                    )
                },
            )?;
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
