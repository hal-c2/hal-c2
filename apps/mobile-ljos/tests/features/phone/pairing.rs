//! Pairing a phone with an environment (features/mobile/
//! pairing-and-environments.feature): the pairing screen as the user
//! touches and types it, against an exchange the scenario sets in
//! place of an MC that sells sessions for pairing links. Ported from
//! mobile-qt's PairingSteps; the steps that want a paired environment's
//! rows wait for the fake pairable MC and are undefined here until it
//! lands.

use hal_c2_mc::pairing::Outcome as Exchanged;

use crate::expect;
use crate::harness::{Outcome, Q, Steps, at, show, text};
use crate::phone::{Phone, PhoneWorld, fake_exchange};
use crate::world::World;

/// The link the scenario is about.
fn link(world: &World) -> String {
    world
        .peek_part::<Phone>()
        .map(|p| p.link.clone())
        .unwrap_or_default()
}

fn phase(world: &World) -> String {
    text(at(&world.state("pairing"), "phase"))
}

fn shown_text(world: &World, object_name: &str) -> Outcome<String> {
    let item = world.item(object_name)?;
    Ok(world.text_of(item, "text"))
}

/// The app's own link to a pairing link, as the MC's /pair page offers it.
fn app_link_to(link: &str) -> String {
    let encoded: String = url::form_urlencoded::byte_serialize(link.as_bytes()).collect();
    format!("hal-c2://pair?pairingUrl={encoded}")
}

/// Types `link` in the field, as a user does, opening the app first
/// if the scenario has not.
fn type_pairing_link(world: &mut World, link: &str) -> Outcome {
    if !world.is_open() {
        world.open()?;
    }
    world.touch("pairingLink")?;
    world.type_text(link)?;
    let field = world.item("pairingLink")?;
    expect!(
        world.text_of(field, "text") == link,
        "the field reads {}",
        world.text_of(field, "text")
    );
    Ok(())
}

/// Touches Pair and waits for the answer.
fn add_environment(world: &mut World) -> Outcome {
    // A phone on its side scrolls down to the button.
    let screen = world.item("pairingScreen")?;
    let (height, content) = (
        world.read(screen, "height").to_number(),
        world.read(screen, "contentHeight").to_number(),
    );
    let engine = world.engine().clone();
    engine
        .write_by_name(
            screen,
            "contentY",
            ljos::prelude::Value::Real((content - height).max(0.0)),
        )
        .map_err(|e| crate::harness::Failure(format!("contentY: {e:?}")))?;
    world.pump()?;
    world.touch("pairingPair")?;
    world.wait_until(
        |world| phase(world) != "pairing",
        |_| "an answer to the pairing link".into(),
    )
}

/// Types `link` in the field and touches Pair, as a user does, and
/// waits for the answer.
fn enter_pairing_link(world: &mut World, link: &str) -> Outcome {
    type_pairing_link(world, link)?;
    add_environment(world)
}

/// What the screen says, for a failure to show.
fn screen_texts(world: &World) -> String {
    world.texts().join(" | ")
}

/// mobile-qt's World's project and thread: the MC the phone pairs with
/// has the shop project and its "Tax line" thread, as the scenarios that
/// open a thread expect, beside whatever the scenario gave it already.
fn seed_shop(world: &mut World) {
    if world.peek_part::<crate::phone::Phone>().is_some_and(|p| p.empty) {
        return;
    }
    let at = |day: &str| format!("2026-09-{day}T09:00:00Z");
    world.mc.projects.entry("shop".into()).or_insert_with(|| {
        serde_json::json!({
            "id": "shop", "title": "shop", "workspaceRoot": "/work/shop",
            "scripts": [], "createdAt": at("01"), "updatedAt": at("01"),
        })
    });
    world.mc.threads.entry("tax-line".into()).or_insert_with(|| {
        serde_json::json!({
            "id": "tax-line", "title": "Tax line", "projectId": "shop",
            "createdAt": "2026-09-23T08:00:00Z", "updatedAt": "2026-09-23T08:00:00Z",
        })
    });
}

/// The thread list, home's on a phone, the sidebar on a tablet.
pub fn thread_list(world: &mut World) -> Outcome<ljos::prelude::ObjectId> {
    world.wait_until(
        |world| world.find("homeScreen").is_some() || world.find("threadSidebar").is_some(),
        |world| format!("the thread list; the screen says: {}", screen_texts(world)),
    )?;
    world.item("homeScreen").or_else(|_| world.item("threadSidebar"))
}

/// The phone pairs with the scenario's MC through its pairing screen and
/// connects to it; then the thread list, when `to_thread_list`.
pub fn pair_with_environment(world: &mut World, to_thread_list: bool) -> Outcome {
    if world.is_open() && phase(world) == "paired" {
        return Ok(());
    }
    seed_shop(world);
    let token = "mc-token".to_owned();
    let (label, environment_id) = (world.mc.label.clone(), world.mc.environment_id.clone());
    world.set_exchange(fake_exchange(
        Exchanged::Paired,
        Some((label, environment_id, token.clone())),
    ));
    world.open()?;
    let link = format!("{}/pair#token={token}", world.mc.origin());
    enter_pairing_link(world, &link)?;
    world.wait_until(
        |world| phase(world) == "paired",
        |world| format!("the phone to pair; it says: {}", screen_texts(world)),
    )?;
    world.wait_until(
        |world| text(at(&world.state("connection"), "phase")) == "connected",
        |world| format!("the connection; it is {}", show(&world.state("connection"))),
    )?;
    if to_thread_list {
        thread_list(world)?;
    }
    Ok(())
}

/// From home, the user opens the environment in Settings, which names it.
pub fn show_environment(world: &mut World, name: &str) -> Outcome {
    if world.find("pairingSettings").is_none() {
        // From a thread, back to where the environment is.
        for _ in 0..3 {
            if world.find("environment").is_some() {
                break;
            }
            world.back()?;
        }
        world.touch("environment")?;
    }
    world.wait_until(
        |world| world.find("pairingSettings").is_some(),
        |world| format!("the environment's settings; the screen says: {}", screen_texts(world)),
    )?;
    world.wait_until(
        |world| {
            world
                .find("environmentName")
                .is_some_and(|item| world.text_of(item, "text") == name)
        },
        |world| format!("the settings to name {name}; the screen says: {}", screen_texts(world)),
    )
}

/// And back out of Settings, a step at a time: its sections, then home.
pub fn leave_environment(world: &mut World) -> Outcome {
    world.back()?;
    world.wait_until(
        |world| world.find("settingsSections").is_some(),
        |world| format!("the settings' sections; the screen says: {}", screen_texts(world)),
    )?;
    world.back()?;
    world.wait_until(
        |world| world.find("homeScreen").is_some(),
        |world| format!("home; the screen says: {}", screen_texts(world)),
    )
}

pub fn register(steps: &mut Steps) {
    steps.step(&format!("the phone is paired with {Q}"), |world, captures, _| {
        let name = captures[0].clone();
        world.mc.label = name.clone();
        pair_with_environment(world, true)?;
        show_environment(world, &name)?;
        leave_environment(world)
    });

    steps.step("the app has never been paired", |world, _, _| {
        expect!(!world.is_open(), "the app is already open");
        expect!(
            !world.pairing_file().exists(),
            "the phone already keeps a pairing"
        );
        Ok(())
    });

    steps.surface_step("the user opens the app", |world, _, _| world.open());

    steps.step(
        "the user is told no environments are connected",
        |world, _, _| {
            world.item("pairingScreen")?;
            expect!(
                shown_text(world, "pairingTitle")? == "No environment connected",
                "the screen says: {}",
                shown_text(world, "pairingTitle")?
            );
            Ok(())
        },
    );

    steps.step(
        "the user is offered to add an environment",
        |world, _, _| {
            let field = world.item("pairingLink")?;
            let pair = world.item("pairingPair")?;
            expect!(
                world.flag(field, "enabled"),
                "the pairing link cannot be entered"
            );
            expect!(
                world.text_of(pair, "text") == "Pair",
                "the button reads {}",
                world.text_of(pair, "text")
            );
            // Its help says where a link comes from.
            expect!(
                shown_text(world, "pairingHelp")?.contains("pairing link"),
                "the screen says: {}",
                shown_text(world, "pairingHelp")?
            );
            Ok(())
        },
    );

    steps.step(
        "the user enters a pairing link that carries a token",
        |world, _, _| {
            if link(world).is_empty() {
                world.phone().link = "http://mc.example:3780/pair#token=abc".into();
            }
            let link = link(world);
            type_pairing_link(world, &link)
        },
    );

    steps.step("the user adds the environment", |world, _, _| {
        add_environment(world)
    });

    steps.step("the pairing token has already been used", |world, _, _| {
        // Another device spent it: this one's exchange is refused.
        world.set_exchange(fake_exchange(Exchanged::Refused, None));
        world.phone().link = "http://mc.example:3780/pair#token=spent".into();
        Ok(())
    });

    steps.step(
        "the environment at the pairing address is offline",
        |world, _, _| {
            world.set_exchange(fake_exchange(Exchanged::Unreachable, None));
            world.phone().link = "http://127.0.0.1:9/pair#token=abc".into();
            Ok(())
        },
    );

    steps.step("the phone has no room to save a session", |world, _, _| {
        world.set_exchange(fake_exchange(Exchanged::Paired, None));
        world.fill_storage();
        Ok(())
    });

    steps.step("the user tries to pair with it", |world, _, _| {
        let link = link(world);
        if !world.is_open() {
            world.open()?;
        }
        enter_pairing_link(world, &link)
    });

    steps.step("the user is told pairing failed", |world, _, _| {
        expect!(
            shown_text(world, "pairingError")?.starts_with("Pairing failed"),
            "the screen says: {}",
            shown_text(world, "pairingError")?
        );
        Ok(())
    });

    steps.step(
        "the user is told the environment could not be reached",
        |world, _, _| {
            expect!(
                shown_text(world, "pairingError")?.contains("could not be reached"),
                "the screen says: {}",
                shown_text(world, "pairingError")?
            );
            Ok(())
        },
    );

    steps.step(
        "the user is told the session could not be saved",
        |world, _, _| {
            let said = shown_text(world, "pairingError")?;
            expect!(
                said.contains("could not be saved on this device")
                    && said.contains("ask the environment for a fresh one"),
                "the screen says: {said}"
            );
            Ok(())
        },
    );

    steps.step(
        "the pairing form keeps what the user entered",
        |world, _, _| {
            let field = world.item("pairingLink")?;
            expect!(
                world.text_of(field, "text") == link(world),
                "the field reads {}",
                world.text_of(field, "text")
            );
            expect!(
                world.flag(field, "enabled"),
                "the field cannot be corrected"
            );
            Ok(())
        },
    );

    steps.step("no environment is added", |world, _, _| {
        expect!(phase(world) == "unpaired", "the phone is {}", phase(world));
        world.item("pairingScreen")?;
        expect!(
            world.find("homeScreen").is_none(),
            "the home screen is showing"
        );
        expect!(!world.pairing_file().exists(), "the phone keeps a pairing");
        Ok(())
    });

    steps.step(
        "the user follows a pairing link from outside the app",
        |world, _, _| {
            world.phone().link = "http://mc.example:3780/pair#token=offered".into();
            if !world.is_open() {
                world.open()?;
            }
            let link = link(world);
            world.follow_link(&app_link_to(&link))?;
            world.wait_until(
                |world| world.find("pairingOffer").is_some(),
                |world| {
                    format!(
                        "the pairing screen with the link; the phone is {}",
                        show(&world.state("pairing"))
                    )
                },
            )
        },
    );

    steps.step("the pairing form holds the link", |world, _, _| {
        expect!(
            shown_text(world, "pairingLink")? == link(world),
            "the field reads {}",
            shown_text(world, "pairingLink")?
        );
        Ok(())
    });

    steps.step(
        "the user is told which address the link would pair with",
        |world, _, _| {
            let offer = world.item("pairingOffer")?;
            expect!(
                world.flag(offer, "visible")
                    && world.text_of(offer, "text").contains("mc.example:3780"),
                "the offer reads {}",
                world.text_of(offer, "text")
            );
            Ok(())
        },
    );

    steps.step(
        "the user followed a pairing link from outside the app",
        |world, _, _| {
            world.phone().link = "http://mc.example:3780/pair#token=offered".into();
            world.open()?;
            let link = link(world);
            world.follow_link(&app_link_to(&link))
        },
    );

    steps.step(
        "the user follows a link from outside the app that carries no pairing link",
        |world, _, _| {
            if !world.is_open() {
                world.open()?;
            }
            world.follow_link("hal-c2://pair?pairingUrl=not-a-link")
        },
    );

    steps.step(
        "the user is told the link is not a pairing link",
        |world, _, _| {
            expect!(
                shown_text(world, "pairingError")?.contains("is not a pairing link"),
                "the screen says: {}",
                shown_text(world, "pairingError")?
            );
            Ok(())
        },
    );

    steps.step("the environment is added to the phone", |world, _, _| {
        // The environment's thread rows want a paired MC's snapshot
        // (the fake pairable MC); until the harness has one, what
        // proves the pairing is the phase, the kept session, and home
        // in the pairing screen's place.
        world.wait_until(
            |world| phase(world) == "paired",
            |world| format!("the phone to pair; it is {}", show(&world.state("pairing"))),
        )?;
        // What the next start opens: a session it can read, with an
        // origin and a token, not just a file.
        expect!(
            hal_c2_mobile::pairing::load(&world.pairing_file()).is_some(),
            "the phone keeps no session it can open"
        );
        world.wait_until(
            |world| world.find("homeScreen").is_some(),
            |_| "the home screen".into(),
        )
    });
}
