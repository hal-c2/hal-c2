//! Pairing a phone with an environment (features/mobile/
//! pairing-and-environments.feature): the pairing screen as the user
//! touches and types it, against an exchange the scenario sets in
//! place of an MC that sells sessions for pairing links. Ported from
//! mobile-qt's PairingSteps; the steps that want a paired environment's
//! rows wait for the fake pairable MC and are undefined here until it
//! lands.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use hal_c2_mc::pairing::Outcome as Exchanged;

use crate::expect;
use crate::harness::{Outcome, Q, Steps, at, show, text};
use crate::phone::home::home_more;
use crate::phone::thread::thread_row;
use crate::phone::{Phone, PhoneWorld, fake_exchange};
use crate::steps::connection_catalog::{expect_told_untrusted, untrusted_link};
use hal_c2_shell::controllers::saved_environments::SavedEnvironments;

use crate::fake_mc::FakeMc;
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

/// What one MC the phone can pair with sells: mobile-qt's PairableMc's
/// HTTP side, as the exchange sees it. A pairing token buys one session.
#[derive(Clone, Default)]
pub struct Seller {
    pub label: String,
    pub environment_id: String,
    pub tokens: Vec<String>,
    pub sessions: Vec<String>,
    pub exchanges: usize,
}

/// The MCs the phone can pair with, by origin.
pub type Market = Arc<Mutex<HashMap<String, Seller>>>;

/// The scenario's market (a World part), and how many links it printed.
#[derive(Default)]
pub struct Pairable {
    pub market: Market,
    exchange: Option<hal_c2_mobile::pairing::Exchange>,
    links: usize,
}

/// An exchange that spends a link's token at the MC its origin names.
fn market_exchange(market: Market) -> hal_c2_mobile::pairing::Exchange {
    Arc::new(move |link, _client| {
        let origin = link.origins.first().cloned().unwrap_or_default();
        let mut market = market.lock().unwrap_or_else(|e| e.into_inner());
        let mut descriptor = serde_json::Map::new();
        let Some(seller) = market.get_mut(&origin) else {
            return hal_c2_mc::pairing::Pairing {
                outcome: Exchanged::Unreachable,
                origin,
                token: String::new(),
                descriptor,
                expires_at: None,
            };
        };
        seller.exchanges += 1;
        descriptor.insert("environmentId".into(), seller.environment_id.clone().into());
        descriptor.insert("label".into(), seller.label.clone().into());
        descriptor.insert(
            "orchestrationProtocolVersion".into(),
            hal_c2_mc::PROTOCOL.into(),
        );
        let paid = match seller.tokens.iter().position(|t| *t == link.token) {
            Some(at) => {
                seller.tokens.remove(at);
                let session = format!("session-{}-{}", seller.environment_id, seller.exchanges);
                seller.sessions.push(session.clone());
                Some(session)
            }
            None => None,
        };
        hal_c2_mc::pairing::Pairing {
            outcome: if paid.is_some() {
                Exchanged::Paired
            } else {
                Exchanged::Refused
            },
            origin,
            token: paid.unwrap_or_default(),
            descriptor,
            expires_at: None,
        }
    })
}

/// The phone pairs through the market from here on (a new exchange
/// restarts the app when it opens next, as a changed setting does).
fn use_market(world: &mut World) {
    let pairable = world.part::<Pairable>();
    let exchange = pairable
        .exchange
        .get_or_insert_with(|| market_exchange(pairable.market.clone()))
        .clone();
    let using = world
        .peek_part::<Phone>()
        .and_then(|p| p.exchange.as_ref())
        .is_some_and(|e| Arc::ptr_eq(e, &exchange));
    if !using {
        world.set_exchange(exchange);
    }
}

/// A fresh pairing link to the MC at `origin`, as `mix hal_c2.pair`
/// prints it.
fn link_to(world: &mut World, origin: &str, label: &str, environment_id: &str) -> String {
    use_market(world);
    let pairable = world.part::<Pairable>();
    pairable.links += 1;
    let token = format!("pair-{environment_id}-{}", pairable.links);
    let mut market = pairable.market.lock().unwrap_or_else(|e| e.into_inner());
    let seller = market.entry(origin.to_owned()).or_default();
    seller.label = label.to_owned();
    seller.environment_id = environment_id.to_owned();
    seller.tokens.push(token.clone());
    format!("{origin}/pair#token={token}")
}

/// What `origin`'s MC sold so far.
pub fn seller(world: &mut World, origin: &str) -> Seller {
    let market = world.part::<Pairable>().market.clone();
    let market = market.lock().unwrap_or_else(|e| e.into_inner());
    market.get(origin).cloned().unwrap_or_default()
}

/// A fresh link to the scenario's own MC.
pub fn own_link(world: &mut World) -> String {
    let (origin, label, id) = (
        world.mc.origin(),
        world.mc.label.clone(),
        world.mc.environment_id.clone(),
    );
    link_to(world, &origin, &label, &id)
}

/// The other environment, `label`, with a project and a thread of its
/// own (mobile-qt's World::another, PairableMc "b").
pub fn another<'a>(world: &'a mut World, label: &str) -> &'a mut FakeMc {
    world.other_mc("mc-b", |mc| {
        mc.environment_id = "env-b".into();
        mc.label = label.to_owned();
        mc.projects.insert(
            "p-b".into(),
            serde_json::json!({
                "id": "p-b", "title": "project of b", "workspaceRoot": "/work/b",
                "scripts": [], "createdAt": "2026-09-01T09:00:00Z", "updatedAt": "2026-09-01T09:00:00Z",
            }),
        );
        mc.threads.insert(
            "t-b".into(),
            serde_json::json!({
                "id": "t-b", "title": OTHER_THREAD, "projectId": "p-b",
                "createdAt": "2026-09-23T08:00:00Z", "updatedAt": "2026-09-23T08:00:00Z",
            }),
        );
    })
}

pub const OTHER_THREAD: &str = "thread of env-b";

fn has_another(world: &World) -> bool {
    world.others.iter().any(|mc| mc.name == "mc-b")
}

/// A fresh link to the other environment.
fn another_link(world: &mut World, label: &str) -> String {
    let mc = another(world, label);
    let (origin, label, id) = (mc.origin(), mc.label.clone(), mc.environment_id.clone());
    link_to(world, &origin, &label, &id)
}

/// The thread each environment's MC has.
fn thread_of(world: &World, label: &str) -> String {
    if label == world.mc.label {
        "Tax line".into()
    } else {
        OTHER_THREAD.into()
    }
}

/// mobile-qt's World's project and thread: the MC the phone pairs with
/// has the shop project and its "Tax line" thread, as the scenarios that
/// open a thread expect, beside whatever the scenario gave it already.
pub fn seed_shop(world: &mut World) {
    if world
        .peek_part::<crate::phone::Phone>()
        .is_some_and(|p| p.empty)
    {
        return;
    }
    let at = |day: &str| format!("2026-09-{day}T09:00:00Z");
    world.mc.projects.entry("shop".into()).or_insert_with(|| {
        serde_json::json!({
            "id": "shop", "title": "shop", "workspaceRoot": "/work/shop",
            "scripts": [], "createdAt": at("01"), "updatedAt": at("01"),
        })
    });
    world
        .mc
        .threads
        .entry("tax-line".into())
        .or_insert_with(|| {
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
    world
        .item("homeScreen")
        .or_else(|_| world.item("threadSidebar"))
}

/// The phone pairs with the scenario's MC through its pairing screen and
/// connects to it; then the thread list, when `to_thread_list`.
pub fn pair_with_environment(world: &mut World, to_thread_list: bool) -> Outcome {
    if world.is_open() && phase(world) == "paired" {
        return Ok(());
    }
    seed_shop(world);
    let link = own_link(world);
    world.open()?;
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

/// From home, the user opens the environment in Settings.
fn open_environment(world: &mut World) -> Outcome {
    if world.find("pairingSettings").is_none() {
        // From a thread, back to where the environment is.
        for _ in 0..3 {
            if world.find("homeMore").is_some() {
                break;
            }
            world.back()?;
        }
        home_more(world, "environment")?;
    }
    world.wait_until(
        |world| world.find("pairingSettings").is_some(),
        |world| {
            format!(
                "the environment's settings; the screen says: {}",
                screen_texts(world)
            )
        },
    )
}

/// The environment in Settings, which names it.
pub fn show_environment(world: &mut World, name: &str) -> Outcome {
    open_environment(world)?;
    world.wait_until(
        |world| {
            world
                .find("environmentName")
                .is_some_and(|item| world.text_of(item, "text") == name)
        },
        |world| {
            format!(
                "the settings to name {name}; the screen says: {}",
                screen_texts(world)
            )
        },
    )
}

/// And back out of Settings, a step at a time: its sections, then home.
pub fn leave_environment(world: &mut World) -> Outcome {
    world.back()?;
    world.wait_until(
        |world| world.find("settingsSections").is_some(),
        |world| {
            format!(
                "the settings' sections; the screen says: {}",
                screen_texts(world)
            )
        },
    )?;
    world.back()?;
    world.wait_until(
        |world| world.find("homeScreen").is_some(),
        |world| format!("home; the screen says: {}", screen_texts(world)),
    )
}

/// The pairing the phone keeps on disk, as JSON.
fn kept_pairing(world: &World) -> serde_json::Value {
    std::fs::read(world.pairing_file())
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default()
}

fn kept_token(world: &World) -> String {
    text(at(&kept_pairing(world), "token"))
}

/// Paired, and connected.
fn await_connection(world: &mut World) -> Outcome {
    world.wait_until(
        |world| phase(world) == "paired",
        |world| format!("the phone to pair; it says: {}", screen_texts(world)),
    )?;
    world.wait_until(
        |world| text(at(&world.state("connection"), "phase")) == "connected",
        |world| format!("the connection; it is {}", show(&world.state("connection"))),
    )
}

/// The environment paired beside the shell's own, as `savedEnvironments`
/// lists it, or null.
fn beside_entry(world: &World, label: &str) -> serde_json::Value {
    world.state("savedEnvironments")["environments"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|e| text(at(e, "label")) == label)
        .cloned()
        .unwrap_or_default()
}

/// The environments the shell's store holds rows of.
fn held(world: &World) -> Vec<String> {
    let mut held = hal_c2_shell::store::with(world.engine(), |s| s.environments());
    held.sort();
    held
}

/// What the screen shows has `said` in it.
fn shows(world: &World, said: &str) -> bool {
    world.texts().iter().any(|t| t.contains(said))
}

/// Waits for the popup named `name` to be up (or gone).
pub fn await_popup(world: &mut World, name: &str, up: bool) -> Outcome {
    world.wait_until(
        |world| {
            world
                .find(name)
                .is_some_and(|item| world.flag(item, "visible"))
                == up
        },
        |world| {
            format!(
                "{name} to be {}; the screen says: {}",
                if up { "up" } else { "gone" },
                screen_texts(world)
            )
        },
    )
}

/// From Settings, the user asks to forget it and is asked whether to.
fn ask_to_forget(world: &mut World, name: &str) -> Outcome {
    world.touch("environmentForget")?;
    await_popup(world, "confirmDialog", true)?;
    expect!(
        shows(world, &format!("Forget {name}?")),
        "the question does not name {name}; the screen says: {}",
        screen_texts(world)
    );
    Ok(())
}

/// From Settings, the user asks to pair with another environment and is
/// at the pairing screen, which says what that costs.
fn choose_to_pair_with_another(world: &mut World) -> Outcome {
    let label = world.mc.label.clone();
    show_environment(world, &label)?;
    pair_another(world)
}

/// From the environment in Settings to the pairing screen, for another.
fn pair_another(world: &mut World) -> Outcome {
    world.touch("environmentPairAnother")?;
    world.wait_until(
        |world| world.find("pairingScreen").is_some(),
        |world| {
            format!(
                "the pairing screen; the screen says: {}",
                screen_texts(world)
            )
        },
    )?;
    let title = shown_text(world, "pairingTitle")?;
    expect!(
        title == "Pair with another environment",
        "the screen says: {}",
        screen_texts(world)
    );
    Ok(())
}

/// The user pairs with `label` from Settings, and it is listed there,
/// beside the one the phone had, connected.
pub fn pair_beside(world: &mut World, label: &str) -> Outcome {
    let link = another_link(world, label);
    choose_to_pair_with_another(world)?;
    enter_pairing_link(world, &link)?;
    world.wait_until(
        |world| world.find("pairingScreen").is_none(),
        |world| {
            format!(
                "the pairing screen to go; the phone is {} and says: {}",
                show(&world.state("pairing")),
                screen_texts(world)
            )
        },
    )?;
    let own = world.mc.label.clone();
    show_environment(world, &own)?;
    world.wait_until(
        |world| text(at(&beside_entry(world, label), "state")) == "connected",
        |world| {
            format!(
                "{label} to connect; the phone lists {}",
                show(&world.state("savedEnvironments"))
            )
        },
    )?;
    let id = another(world, label).environment_id.clone();
    world.wait_until(
        |world| world.find(&format!("savedEnvironment:{id}")).is_some(),
        |world| format!("{label}'s row; the screen says: {}", screen_texts(world)),
    )
}

/// Saves the phone's own environment beside itself too (#1746), with
/// `credential`; connected when `connect`.
fn keep_beside_itself(world: &mut World, label: &str, credential: &str, connect: bool) -> Outcome {
    expect!(
        world.mc.label == label,
        "the environment is {}",
        world.mc.label
    );
    let copy = hal_c2_shell::saved_environments::SavedEnvironment {
        id: world.mc.environment_id.clone(),
        label: world.mc.label.clone(),
        origin: world.mc.origin(),
        expires_at: String::new(),
    };
    if connect {
        let saved =
            world.with::<SavedEnvironments, _>(|c, engine| c.save(engine, copy, credential))?;
        if let Err(why) = saved {
            crate::fail!("the copy beside itself could not be saved: {why}");
        }
        world.pump()?;
        expect!(
            !beside_entry(world, label).is_null(),
            "the phone lists {}",
            show(&world.state("savedEnvironments"))
        );
    } else {
        // Only the record and its credential, as a tablet's Settings
        // leave them: what the next start reads.
        let path = world
            .home_dir()
            .join("data")
            .join(hal_c2_shell::saved_environments::FILE);
        let mut catalog = hal_c2_shell::saved_environments::EnvironmentCatalog::open(
            &path,
            world.secrets.clone(),
        );
        if let Err(why) = catalog.save(copy, credential) {
            crate::fail!("the newer session could not be saved: {why}");
        }
    }
    Ok(())
}

/// The kinds of link from outside the app that are not pairing links.
fn not_a_pairing_link(kind: &str, inner: &str) -> String {
    match kind {
        "carries no pairing link" => "hal-c2://pair".into(),
        "carries something other than a web address" => {
            app_link_to("javascript:alert(1)//#token=abc")
        }
        "carries another link into the app" => app_link_to(&app_link_to(inner)),
        _ => {
            let encoded: String = url::form_urlencoded::byte_serialize(inner.as_bytes()).collect();
            format!("hal-c2://thread/env-a/tax-line?pairingUrl={encoded}")
        }
    }
}

pub fn register(steps: &mut Steps) {
    steps.step(
        &format!("the phone is paired with {Q}"),
        |world, captures, _| {
            let name = captures[0].clone();
            world.mc.label = name.clone();
            pair_with_environment(world, true)?;
            show_environment(world, &name)?;
            leave_environment(world)
        },
    );

    steps.step("the app has never been paired", |world, _, _| {
        expect!(!world.is_open(), "the app is already open");
        expect!(
            !world.pairing_file().exists(),
            "the phone already keeps a pairing"
        );
        Ok(())
    });

    // An app still open comes to the front; one that is not starts.
    steps.surface_step("the user opens the app", |world, _, _| {
        if world.is_open() {
            crate::phone::notifications::foreground(world)
        } else {
            world.open()
        }
    });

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
            // Once the exchange is back, which is off the UI thread.
            world.wait_until(
                |world| {
                    shown_text(world, "pairingError").is_ok_and(|said| {
                        said.contains("could not be saved on this device")
                            && said.contains("ask the environment for a fresh one")
                    })
                },
                |world| {
                    format!(
                        "the phone to say so; the screen says: {}",
                        screen_texts(world)
                    )
                },
            )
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

    steps.surface_step(
        "the user pairs with its address typed without a scheme",
        |world, _, _| {
            // The app's own exchange, over the network.
            world.set_exchange(Arc::new(hal_c2_mc::pairing::exchange));
            let link = untrusted_link(world)?;
            world.open()?;
            if phase(world) == "paired" {
                thread_list(world)?;
                open_environment(world)?;
                pair_another(world)?;
            }
            enter_pairing_link(world, &link)
        },
    );

    steps.surface_step(
        "the user is told its certificate is not trusted and how to write the address for plain HTTP",
        |world, _, _| {
            let said = shown_text(world, "pairingError")?;
            expect_told_untrusted(world, &said)
        },
    );

    steps.surface_step("no environment is added", |world, _, _| {
        world.item("pairingScreen")?;
        let beside = world.state("savedEnvironments")["environments"].clone();
        expect!(
            beside.as_array().is_none_or(Vec::is_empty),
            "the phone lists {}",
            show(&beside)
        );
        if world.mc.connected() {
            // The one it had is still its own.
            let pairing = world.state("pairing");
            expect!(
                text(at(&pairing, "phase")) == "paired"
                    && text(at(&pairing, "origin")) == world.mc.origin()
                    && text(at(&kept_pairing(world), "origin")) == world.mc.origin(),
                "the phone is {} and keeps {}",
                show(&pairing),
                show(&kept_pairing(world))
            );
            return Ok(());
        }
        expect!(phase(world) == "unpaired", "the phone is {}", phase(world));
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
            let address = url::Url::parse(&link(world))
                .map(|url| url.origin().ascii_serialization())
                .unwrap_or_default();
            let said = world.text_of(offer, "text");
            expect!(
                world.flag(offer, "visible")
                    && said.contains("from outside HAL-C2")
                    && said.contains(&format!("the environment at {address}.")),
                "the offer reads {said}"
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
        "the user is told the link is not a pairing link",
        |world, _, _| {
            let said = "The link that opened HAL-C2 is not a pairing link. Nothing was changed.";
            world.wait_until(
                |world| shows(world, said),
                |world| {
                    format!(
                        "the phone to say so; the screen says: {}",
                        screen_texts(world)
                    )
                },
            )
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

    // The first is the shell's own, the second paired beside it.
    steps.step(
        &format!("the phone is paired with {Q} and {Q}"),
        |world, c, _| {
            world.mc.label = c[0].clone();
            pair_with_environment(world, true)?;
            pair_beside(world, &c[1])?;
            leave_environment(world)?;
            thread_row(world, "Tax line")?;
            thread_row(world, OTHER_THREAD)?;
            Ok(())
        },
    );

    // An interrupted promote or re-pair (#1746): pairing.json was
    // written, the saved copy never removed, so the phone's own
    // environment is in the catalog beside itself too.
    steps.step(
        &format!("the phone also keeps {Q} beside itself"),
        |world, c, _| {
            let session = kept_token(world);
            keep_beside_itself(world, &c[0], &session, true)
        },
    );

    // What a tablet's Settings > Connections saves (#1746).
    steps.step(
        &format!("the phone also keeps a newer session for {Q} beside itself"),
        |world, c, _| keep_beside_itself(world, &c[0], "session-newer", false),
    );

    steps.step(
        &format!("the newer session for {Q} is still on the phone"),
        |world, c, _| {
            expect!(
                world.mc.label == c[0],
                "the environment is {}",
                world.mc.label
            );
            let id = world.mc.environment_id.clone();
            let kept = world.with::<SavedEnvironments, _>(|c, _| {
                c.catalog().map(|catalog| catalog.connect(&id).credential)
            })?;
            expect!(
                kept.as_deref() == Some("session-newer"),
                "the phone kept {kept:?}"
            );
            Ok(())
        },
    );

    // A tablet's Settings > Connections; the phone's layout leaves that
    // page out.
    steps.step(
        &format!("the user removes the saved copy of {Q} in the connection settings"),
        |world, c, _| {
            expect!(
                world.mc.label == c[0],
                "the environment is {}",
                world.mc.label
            );
            let id = world.mc.environment_id.clone();
            // Once the copy's own connection serves it, its threads are
            // that one's to take along.
            world.wait_until(
                |world| {
                    hal_c2_shell::store::with(world.engine(), |s| s.link_serving(&id).is_some())
                },
                |_| "the copy's connection to serve it".into(),
            )?;
            world.dispatch("savedEnvironments.remove", serde_json::json!({ "id": id }))?;
            world.pump()
        },
    );

    steps.step("the app is closed and opened again", |world, _, _| {
        world.close()?;
        world.open()
    });

    // Kept once: the pairing, on the session it had, and nothing beside it.
    steps.step(
        &format!("{Q} is kept once, as the phone's own environment"),
        |world, c, _| {
            await_connection(world)?;
            let pairing = world.state("pairing");
            expect!(
                text(at(&pairing, "label")) == c[0]
                    && text(at(&pairing, "origin")) == world.mc.origin(),
                "the phone is paired with {}",
                show(&pairing)
            );
            expect!(
                beside_entry(world, &c[0]).is_null(),
                "the phone keeps it beside itself too: {}",
                show(&world.state("savedEnvironments"))
            );
            let origin = world.mc.origin();
            let last = seller(world, &origin)
                .sessions
                .last()
                .cloned()
                .unwrap_or_default();
            expect!(
                kept_token(world) == last,
                "the phone keeps {}",
                show(&kept_pairing(world))
            );
            let id = world.mc.environment_id.clone();
            world.wait_until(
                |world| held(world) == vec![id.clone()],
                |world| format!("the phone to hold {id}; it holds {:?}", held(world)),
            )?;
            thread_row(world, "Tax line")?;
            Ok(())
        },
    );

    steps.surface_step(
        &format!("the user removes {Q} and confirms"),
        |world, c, _| {
            let name = c[0].clone();
            if has_another(world) && name != world.mc.label {
                // One paired beside the first is removed from its row in the
                // first one's Settings.
                let own = world.mc.label.clone();
                show_environment(world, &own)?;
                let id = another(world, &name).environment_id.clone();
                world.touch(&format!("savedEnvironmentRemove:{id}"))?;
                await_popup(world, "confirmDialog", true)?;
                expect!(
                    shows(world, &format!("Forget {name}?")),
                    "the question does not name {name}; the screen says: {}",
                    screen_texts(world)
                );
            } else {
                show_environment(world, &name)?;
                ask_to_forget(world, &name)?;
            }
            world.touch("confirmAccept")
        },
    );

    steps.step(
        &format!("the user starts to remove {Q} but cancels"),
        |world, c, _| {
            show_environment(world, &c[0])?;
            ask_to_forget(world, &c[0])?;
            world.touch("confirmCancel")
        },
    );

    steps.step(
        &format!("the user starts to remove {Q} but presses Back"),
        |world, c, _| {
            show_environment(world, &c[0])?;
            ask_to_forget(world, &c[0])?;
            world.let_popups_settle()?;
            world.back()?;
            world.sync()
        },
    );

    steps.step(&format!("{Q} is no longer listed"), |world, c, _| {
        let name = c[0].clone();
        if has_another(world) {
            // Another environment is left, and Settings, where the user
            // was, shows it.
            let thread = thread_of(world, &name);
            await_popup(world, "confirmDialog", false)?;
            world.wait_until(
                |world| {
                    let pairing = world.state("pairing");
                    text(at(&pairing, "phase")) == "paired"
                        && text(at(&pairing, "label")) != name
                        && beside_entry(world, &name).is_null()
                },
                |world| {
                    format!(
                        "{name} to go; the phone is {} beside {}",
                        show(&world.state("pairing")),
                        show(&world.state("savedEnvironments"))
                    )
                },
            )?;
            world.item("pairingSettings")?;
            expect!(
                !shows(world, &name),
                "{name} is still on screen, which says: {}",
                screen_texts(world)
            );
            world.wait_until(
                |world| !show(&world.state("sidebar")).contains(&thread),
                |world| {
                    format!(
                        "{thread} to leave the thread list: {}",
                        show(&world.state("sidebar"))
                    )
                },
            )?;
            let gone = if name == world.mc.label {
                world.mc.environment_id.clone()
            } else {
                another(world, &name).environment_id.clone()
            };
            expect!(
                !held(world).contains(&gone),
                "the phone holds {:?}",
                held(world)
            );
            return Ok(());
        }
        world.wait_until(
            |world| phase(world) == "unpaired" && world.find("pairingScreen").is_some(),
            |world| {
                format!(
                    "the pairing screen; the phone is {} and says: {}",
                    phase(world),
                    screen_texts(world)
                )
            },
        )?;
        await_popup(world, "confirmDialog", false)?;
        expect!(
            !shows(world, &name) && world.find("homeScreen").is_none(),
            "{name} is still on screen, which says: {}",
            screen_texts(world)
        );
        expect!(
            !world.pairing_file().exists(),
            "the phone still keeps the pairing"
        );
        // Nothing on the screen would show a copy left beside it (#1746).
        let id = world.mc.environment_id.clone();
        let kept = world.with::<SavedEnvironments, _>(|c, _| {
            c.catalog()
                .is_some_and(|catalog| catalog.find(&id).is_some())
        })?;
        expect!(
            !kept,
            "the phone still keeps {name} in its saved environments"
        );
        Ok(())
    });

    steps.step(
        "its cached threads are removed from the phone",
        |world, _, _| {
            // Whatever was on its way when it was removed has arrived.
            world.sync()?;
            let (threads, projects) = hal_c2_shell::store::with(world.engine(), |s| {
                (s.threads().len(), s.projects().len())
            });
            expect!(
                threads == 0 && projects == 0 && held(world).is_empty(),
                "the phone still holds {threads} threads"
            );
            expect!(
                !show(&world.state("sidebar")).contains("Tax line"),
                "the thread list still has them: {}",
                show(&world.state("sidebar"))
            );
            // Nothing the phone keeps on disk names them, and a restart shows
            // none.
            fn kept(dir: &std::path::Path, found: &mut Vec<String>) {
                for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
                    let path = entry.path();
                    if path.is_dir() {
                        kept(&path, found);
                    } else if std::fs::read(&path)
                        .is_ok_and(|b| b.windows(8).any(|w| w == b"Tax line"))
                    {
                        found.push(path.display().to_string());
                    }
                }
            }
            world.close()?;
            let mut found = Vec::new();
            kept(world.home_dir(), &mut found);
            expect!(
                found.is_empty(),
                "the phone keeps them in {}",
                found.join(", ")
            );
            let sockets = world.mc.connections.len();
            world.open()?;
            world.item("pairingScreen")?;
            expect!(
                !shows(world, "Tax line"),
                "the restarted app says: {}",
                screen_texts(world)
            );
            world.pump()?;
            expect!(
                world.mc.connections.len() == sockets,
                "the restarted app connected to the environment"
            );
            Ok(())
        },
    );

    steps.step(&format!("the user pairs with {Q} again"), |world, c, _| {
        expect!(
            world.mc.label == c[0],
            "the environment is {}",
            world.mc.label
        );
        let link = own_link(world);
        choose_to_pair_with_another(world)?;
        enter_pairing_link(world, &link)?;
        await_connection(world)
    });

    steps.surface_step(&format!("{Q} is listed once"), |world, c, _| {
        // Back where the user started from, Settings names it, at its
        // address.
        show_environment(world, &c[0])?;
        let address = shown_text(world, "environmentAddress")?;
        expect!(address == world.mc.origin(), "its address reads {address}");
        leave_environment(world)?;
        // One environment, with its threads once, on the session the
        // second link bought.
        thread_row(world, "Tax line")?;
        let id = world.mc.environment_id.clone();
        expect!(held(world) == vec![id], "the phone holds {:?}", held(world));
        let sidebar = show(&world.state("sidebar"));
        expect!(
            sidebar.matches("Tax line").count() == 1,
            "the thread list is {sidebar}"
        );
        let origin = world.mc.origin();
        let sold = seller(world, &origin);
        expect!(
            sold.sessions.len() == 2 && sold.tokens.is_empty(),
            "the MC sold {} sessions",
            sold.sessions.len()
        );
        world.wait_until(
            |world| kept_token(world) == sold.sessions[1],
            |world| {
                format!(
                    "the phone to keep its new session; it keeps {}",
                    show(&kept_pairing(world))
                )
            },
        )
    });

    steps.step(
        "the user chooses to pair with another environment",
        |world, _, _| choose_to_pair_with_another(world),
    );

    steps.step(
        &format!("the user is told that pairing adds an environment beside {Q}"),
        |world, c, _| {
            let said = shown_text(world, "pairingBeside")?;
            expect!(
                said.contains(&format!("paired with {} at {}", c[0], world.mc.origin()))
                    && said.ends_with("adds another environment beside it."),
                "the screen says: {}",
                screen_texts(world)
            );
            Ok(())
        },
    );

    steps.step(
        "the user starts to pair with another environment but goes back",
        |world, _, _| {
            choose_to_pair_with_another(world)?;
            world.touch("pairingCancel")
        },
    );

    steps.step(
        &format!("the user pairs with the environment {Q} too"),
        |world, c, _| pair_beside(world, &c[0]),
    );

    steps.step(
        &format!("the user tries to pair with the environment {Q} too"),
        |world, c, _| {
            let link = another_link(world, &c[0]);
            choose_to_pair_with_another(world)?;
            world.phone().link = link.clone();
            enter_pairing_link(world, &link)
        },
    );

    // As it was before the link was spent: the environment's name and
    // address, the session the device keeps, and the connection that
    // session opened.
    steps.step(
        &format!("the phone is still paired with {Q} and connected"),
        |world, c, _| {
            let pairing = world.state("pairing");
            expect!(
                text(at(&pairing, "phase")) == "paired"
                    && text(at(&pairing, "label")) == c[0]
                    && text(at(&pairing, "origin")) == world.mc.origin(),
                "the phone is {}",
                show(&pairing)
            );
            let origin = world.mc.origin();
            let first = seller(world, &origin)
                .sessions
                .first()
                .cloned()
                .unwrap_or_default();
            expect!(
                kept_token(world) == first,
                "the phone keeps {}",
                show(&kept_pairing(world))
            );
            expect!(
                text(at(&world.state("connection"), "phase")) == "connected",
                "the connection is {}",
                show(&world.state("connection"))
            );
            world.sync()?;
            expect!(
                show(&world.state("sidebar")).contains("Tax line"),
                "the thread list is {}",
                show(&world.state("sidebar"))
            );
            if has_another(world) {
                let other = another(world, "Office Mac");
                expect!(
                    other.connections.is_empty(),
                    "the phone connected to the other environment"
                );
                expect!(
                    beside_entry(world, "Office Mac").is_null(),
                    "the phone lists {}",
                    show(&world.state("savedEnvironments"))
                );
            }
            // And the way back from the pairing screen leads to it, in
            // Settings where the user set out.
            world.back()?;
            world.wait_until(
                |world| world.find("pairingScreen").is_none(),
                |world| {
                    format!(
                        "the pairing screen to go; the screen says: {}",
                        screen_texts(world)
                    )
                },
            )?;
            let name = shown_text(world, "environmentName")?;
            expect!(
                name == c[0],
                "the settings do not name {}; the screen says: {}",
                c[0],
                screen_texts(world)
            );
            Ok(())
        },
    );

    // One thread list, with a thread of each environment's in it.
    steps.step(
        &format!("threads from {Q} and {Q} are listed together"),
        |world, c, _| {
            let list = thread_list(world)?;
            for label in [&c[0], &c[1]] {
                let title = thread_of(world, label);
                let row = thread_row(world, &title)?;
                expect!(
                    world.find_under(list, |_, item| item == row).is_some(),
                    "the thread of {label} is not in the thread list"
                );
            }
            Ok(())
        },
    );

    steps.step(&format!("{Q} and {Q} are both listed"), |world, c, _| {
        let (origin, id) = {
            let other = another(world, &c[1]);
            (other.origin(), other.environment_id.clone())
        };
        // Settings names the first, at its address, and lists the second
        // beside it.
        show_environment(world, &c[0])?;
        let address = shown_text(world, "environmentAddress")?;
        expect!(address == world.mc.origin(), "its address reads {address}");
        world.item(&format!("savedEnvironment:{id}"))?;
        expect!(
            text(at(&beside_entry(world, &c[1]), "origin")) == origin,
            "the phone lists {}",
            show(&world.state("savedEnvironments"))
        );
        leave_environment(world)?;
        // Both environments' threads, on a connection each.
        thread_row(world, "Tax line")?;
        thread_row(world, OTHER_THREAD)?;
        let mut want = vec![world.mc.environment_id.clone(), id];
        want.sort();
        expect!(held(world) == want, "the phone holds {:?}", held(world));
        expect!(
            text(at(&kept_pairing(world), "origin")) == world.mc.origin(),
            "the phone keeps {}",
            show(&kept_pairing(world))
        );
        let other_connected = another(world, &c[1]).connected();
        expect!(
            world.mc.connected() && other_connected,
            "the phone is not connected to both"
        );
        Ok(())
    });

    steps.step(
        "the user (?:follows|followed) a pairing link to another environment from outside the app",
        |world, _, _| {
            let link = another_link(world, "Office Mac");
            world.phone().link = link.clone();
            if !world.is_open() {
                world.open()?;
            }
            world.follow_link(&app_link_to(&link))?;
            world.wait_until(
                |world| world.find("pairingOffer").is_some(),
                |world| {
                    format!(
                        "the pairing screen with the link; the phone is {} and says: {}",
                        show(&world.state("pairing")),
                        screen_texts(world)
                    )
                },
            )
        },
    );

    steps.step(
        &format!("the phone stays paired with {Q}"),
        |world, c, _| {
            let pairing = world.state("pairing");
            expect!(
                text(at(&pairing, "phase")) == "paired"
                    && text(at(&pairing, "label")) == c[0]
                    && text(at(&pairing, "origin")) == world.mc.origin(),
                "the phone is {}",
                show(&pairing)
            );
            // On the session it had: nothing was spent, here or anywhere else.
            let origin = world.mc.origin();
            let sold = seller(world, &origin);
            expect!(
                sold.sessions.len() == 1 && kept_token(world) == sold.sessions[0],
                "the phone keeps {} and the MC sold {} sessions",
                show(&kept_pairing(world)),
                sold.sessions.len()
            );
            expect!(
                sold.exchanges == 1,
                "the MC saw {} exchanges",
                sold.exchanges
            );
            if has_another(world) {
                let (origin, connections) = {
                    let other = another(world, "Office Mac");
                    (other.origin(), other.connections.len())
                };
                let other = seller(world, &origin);
                expect!(
                    other.exchanges == 0 && connections == 0 && other.tokens.len() == 1,
                    "the other environment heard from the phone"
                );
            }
            expect!(
                text(at(&world.state("connection"), "phase")) == "connected",
                "the connection is {}",
                show(&world.state("connection"))
            );
            Ok(())
        },
    );

    steps.step("the user goes back without pairing", |world, _, _| {
        world.back()?;
        // Where the user was: the thread list, with the environment's threads.
        world.wait_until(
            |world| world.find("pairingScreen").is_none(),
            |world| {
                format!(
                    "the pairing screen to go; the screen says: {}",
                    screen_texts(world)
                )
            },
        )?;
        thread_row(world, "Tax line")?;
        Ok(())
    });

    steps.step(
        "the user follows a link from outside the app that (carries no pairing link|carries something other than a web address|carries another link into the app|leads elsewhere in the app)",
        |world, c, _| {
            if !world.is_open() {
                world.open()?;
            }
            let inner = if world.mc.connected() {
                own_link(world)
            } else {
                "http://mc.example:3780/pair#token=inner".into()
            };
            world.follow_link(&not_a_pairing_link(&c[0], &inner))
        },
    );

    steps.surface_step(&format!("{Q} is still listed"), |world, c, _| {
        // The question is gone, and Settings still names the environment.
        await_popup(world, "confirmDialog", false)?;
        world.item("pairingSettings")?;
        let name = shown_text(world, "environmentName")?;
        expect!(
            name == c[0],
            "the settings do not name {}; the screen says: {}",
            c[0],
            screen_texts(world)
        );
        expect!(phase(world) == "paired", "the phone is {}", phase(world));
        expect!(
            world.pairing_file().exists(),
            "the phone no longer keeps the pairing"
        );
        leave_environment(world)?;
        let thread = thread_of(world, &c[0]);
        thread_row(world, &thread)?;
        // One that took the removed one's place may still be answering.
        world.wait_until(
            |world| text(at(&world.state("connection"), "phase")) == "connected",
            |world| {
                format!(
                    "the phone to connect; the connection is {}",
                    show(&world.state("connection"))
                )
            },
        )
    });

    // Before it paired with several environments the phone kept its one in
    // pairing.json, with no session expiry and no catalog of others beside
    // it.
    steps.surface_step(
        "the phone holds environments paired with an earlier version of the app",
        |world, _, _| {
            if world.is_open() {
                world.close()?;
            }
            // Pairing from here on is the market's, which sells nothing
            // unless the phone pairs again.
            use_market(world);
            if world.mc.label.is_empty() {
                world.mc.label = "My MacBook".into();
            }
            let origin = world.mc.origin();
            world.part::<Damaged>().sold = seller(world, &origin).sessions.len();
            // The earlier version kept only where the MC is and the
            // session for it: the name and id are this version's.
            let earlier = serde_json::json!({
                "origin": world.mc.origin(),
                "token": EARLIER_SESSION,
            });
            let path = world.pairing_file();
            let written = path
                .parent()
                .map_or(Ok(()), std::fs::create_dir_all)
                .and_then(|()| std::fs::write(&path, earlier.to_string()));
            expect!(
                written.is_ok(),
                "the earlier pairing could not be written: {written:?}"
            );
            Ok(())
        },
    );
    steps.surface_step("the user opens the updated app", |world, _, _| world.open());
    steps.surface_step(
        "the same environments are paired on the phone",
        |world, _, _| {
            await_connection(world)?;
            let pairing = world.state("pairing");
            expect!(
                text(at(&pairing, "label")) == world.mc.label
                    && text(at(&pairing, "origin")) == world.mc.origin(),
                "the phone is paired with {}",
                show(&pairing)
            );
            let held = held(world);
            expect!(
                held == [world.mc.environment_id.clone()],
                "the phone holds {}",
                held.join(", ")
            );
            // On the session the earlier version kept: nothing asked the user
            // to pair again.
            let origin = world.mc.origin();
            let sold = seller(world, &origin).sessions.len() - world.part::<Damaged>().sold;
            // The connection it is on now.
            let earlier = world
                .mc
                .connections
                .last()
                .is_some_and(|url| url.contains(EARLIER_SESSION));
            expect!(
                sold == 0 && earlier,
                "the MC sold {sold} sessions; the phone connected with {:?}",
                world.mc.connections
            );
            Ok(())
        },
    );
    steps.surface_step(
        "they are kept in the phone's current format",
        |world, _, _| {
            let id = world.mc.environment_id.clone();
            world.wait_until(
                |world| text(at(&kept_pairing(world), "environmentId")) == id,
                |world| {
                    format!(
                        "the pairing to be saved again; the phone keeps {}",
                        show(&kept_pairing(world))
                    )
                },
            )?;
            // What this version reads back, as it reads its own.
            let kept = hal_c2_mobile::pairing::load(&world.pairing_file());
            expect!(
                kept.as_ref()
                    .is_some_and(|kept| kept.origin == world.mc.origin()
                        && kept.token == EARLIER_SESSION
                        && kept.label == world.mc.label
                        && kept.environment_id == world.mc.environment_id),
                "the phone keeps {}",
                show(&kept_pairing(world))
            );
            Ok(())
        },
    );

    steps.surface_step(
        "the phone's record of paired environments is damaged",
        |world, _, _| {
            if world.is_open() {
                world.close()?;
            }
            world.part::<Damaged>().connections = world.mc.connections.len();
            let path = world.pairing_file();
            let written = path
                .parent()
                .map_or(Ok(()), std::fs::create_dir_all)
                .and_then(|()| std::fs::write(&path, r#"{"origin": "http://127.0.0.1:1", "tok"#));
            expect!(
                written.is_ok(),
                "the pairing could not be written: {written:?}"
            );
            Ok(())
        },
    );
    steps.surface_step("the app starts", |world, _, _| world.open());
    steps.surface_step(
        "the phone starts with no paired environments",
        |world, _, _| {
            world.wait_until(
                |world| world.find("pairingScreen").is_some(),
                |world| {
                    format!(
                        "the pairing screen; the phone says: {}",
                        screen_texts(world)
                    )
                },
            )?;
            expect!(phase(world) == "unpaired", "the phone is {}", phase(world));
            // Paired beside it, none either.
            let beside = world.state("savedEnvironments")["environments"].clone();
            expect!(
                beside.as_array().is_none_or(Vec::is_empty),
                "the phone keeps {}",
                show(&beside)
            );
            expect!(
                world.find("homeScreen").is_none(),
                "the home screen is showing"
            );
            let before = world.part::<Damaged>().connections;
            expect!(
                world.mc.connections.len() == before,
                "the phone connected to an environment"
            );
            Ok(())
        },
    );
}

/// The session an earlier version of the app kept.
const EARLIER_SESSION: &str = "session-from-an-earlier-version";

/// What the MC had seen before the phone started on a record it kept.
#[derive(Default)]
struct Damaged {
    /// Connections, before a damaged record.
    connections: usize,
    /// Sessions sold, before an earlier version's record.
    sold: usize,
}
