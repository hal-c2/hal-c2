//! The phone as the scenarios' app: the engine main.rs builds, with the
//! phone's controllers beside the shell's, for desktop's World
//! (apps/desktop/shell/tests/features/world.rs), which this runner
//! shares with the desktop's steps. What only the phone has (its root,
//! pairing, its touches) is `phone/`.

use std::rc::Rc;

use hal_c2_shell::Launch;
use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::mc::Mc;
use ljos::App;
use ljos::prelude::Engine;

use crate::phone::{self, Phone};
use crate::world::World;

/// This surface's name in features/ (`@mobile`, `@backlog-mobile`).
pub const NAME: &str = "mobile";

/// The desktop shell's crate (apps/desktop/shell), which the shared
/// steps find the checkout's files from.
pub const SHELL_DIR: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../desktop/shell");

/// The desktop app's binary: none is built beside the phone, so a step
/// that runs it fails here.
pub const DESKTOP_BIN: &str = "hal-c2-ljos-is-not-built-for-the-phone";

/// A phone's window until a step gives it another size.
pub const WINDOW: (f64, f64) = phone::PHONE;

/// The engine as the phone's main.rs builds it.
pub fn engine() -> Engine {
    App::new("features-mobile")
        .locale("en_US")
        .register(hal_c2_mobile::register)
        .build_engine()
}

/// The phone runs no MC of its own: what it shows comes from the
/// environments it paired with, and no local folder is its to open.
pub fn launch(launch: &mut Launch) {
    launch.mc_origin = None;
    launch.allow_local_folder_import = false;
    launch.browser_storage = Some("hal-c2-mobile-features".into());
}

/// Starts the shell with the phone's controllers, as main.rs does
/// (`hal_c2_mobile::install`, `start_with`, `hal_c2_mobile::start`), with
/// the scenario's pairing exchange, where its session goes, and the
/// scenario's push system.
pub fn start(world: &mut World, engine: &Engine, launch: &Launch, connection: Rc<dyn Mc>) {
    hal_c2_mobile::install(engine, launch.data_dir.clone(), launch.config_dir.clone());
    phone::notifications::install(world, engine);
    phone::scan::install(world, engine);
    phone::maintenance::install(world, engine);
    let phone = world.peek_part::<Phone>();
    let exchange = phone
        .and_then(|p| p.exchange.clone())
        .unwrap_or_else(phone::default_exchange);
    hal_c2_mobile::pairing::set_exchange(engine, exchange);
    if phone.is_some_and(|p| p.no_terminal) {
        hal_c2_shell::controllers::terminals::set_supported(engine, false);
    }
    hal_c2_shell::start_with(engine, launch, connection, hal_c2_mobile::registrations());
    Bridge::of(engine).set_local_folder_import_enabled(engine, false);
    hal_c2_mobile::start(engine);
    hal_c2_shell::theme::set_application_font(engine);
}

/// Once the app is running: how long its connection checks wait, as the
/// phone chose at its start (a step may shorten it later).
pub fn started(world: &mut World) {
    let probe = world.client().probe_timeout();
    world.part::<Phone>().probe_timeout = Some(probe);
}

/// The user is on the page `page_id` of the open Space. The phone counts
/// a page as shown only while its Space screen is on it (SpaceScreen's
/// `pageOnShow`, `space.pageShown`): with that screen up, the page opens
/// on it as a touch on its row opens it; with none (a scenario that
/// drives the shell, not the phone's screens), the step says so in its
/// place, as the screen would on that page.
pub fn show_page(world: &mut World, page_id: &str) -> crate::harness::Outcome {
    use crate::phone::PhoneWorld;
    match world.find("spaceScreen") {
        Some(screen) => {
            let engine = world.engine().clone();
            engine
                .invoke_by_name(screen, "openPage", &[ljos::prelude::Value::from(page_id)])
                .map_err(|e| crate::harness::Failure(format!("openPage: {e:?}")))?;
        }
        None => world.dispatch("space.pageShown", serde_json::json!({"shown": true}))?,
    }
    world.sync()
}

/// The phone's own Files panel, in its thread's screen and at the
/// phone's size: opened as the user opens it, from the thread's bar or its
/// menu, when it is not on screen already.
pub fn files_panel(world: &mut World) -> crate::harness::Outcome<Option<crate::brick::Brick>> {
    use crate::phone::PhoneWorld;
    let panel = |w: &World| PhoneWorld::find(w, "filesPanel");
    let screen = |w: &World| format!("the screen says: {}", w.texts().join(" | "));
    world.open()?;
    if panel(world).is_none() {
        world.wait_until(
            |w| {
                panel(w).is_some()
                    || (PhoneWorld::find(w, "threadMenu").is_some()
                        && w.state("route")["kind"] == "thread")
            },
            |w| format!("a thread whose files can be opened; {}", screen(w)),
        )?;
        if panel(world).is_none() {
            phone::thread::open_panel(world, "files")?;
        }
        world.wait_until(
            |w| panel(w).is_some(),
            |w| format!("the thread's files; {}", screen(w)),
        )?;
    }
    Ok(panel(world).map(crate::brick::Brick::over))
}

/// Opens a Space search hit on the phone: brings up `SpaceScreen` for the
/// current Space and invokes `SpaceScreen.openPage(pageId, blockId)` (the
/// exact function `SpacePagesView.qml` calls when a search hit is tapped).
pub fn open_search_hit(
    world: &mut World,
    page_id: &str,
    block_id: &str,
) -> crate::harness::Outcome {
    use crate::phone::PhoneWorld;
    let space_id = crate::steps::space::with_space(world, |s, _| s.space_id().to_owned())?;
    if !space_id.is_empty() {
        phone::space::look(world, &space_id)?;
    } else {
        phone::space::open_spaces(world)?;
    }
    let screen = PhoneWorld::find(world, "spaceScreen")
        .ok_or_else(|| crate::harness::Failure("the phone has no spaceScreen".into()))?;
    let engine = world.engine().clone();
    let args = if block_id.is_empty() {
        vec![ljos::prelude::Value::from(page_id)]
    } else {
        vec![
            ljos::prelude::Value::from(page_id),
            ljos::prelude::Value::from(block_id),
        ]
    };
    engine
        .invoke_by_name(screen, "openPage", &args)
        .map_err(|e| crate::harness::Failure(format!("openPage: {e:?}")))?;
    world.sync()
}

/// The phone's own Space page view (`SpacePageView` inside `SpaceScreen`).
pub fn space_page(world: &mut World) -> crate::harness::Outcome<Option<crate::brick::Brick>> {
    use crate::phone::PhoneWorld;
    Ok(PhoneWorld::find(world, "spacePageView").map(crate::brick::Brick::over))
}

/// The pull request's review in the phone's thread, at its size. The brick is
/// over the phone's whole screen, since the review's menus open above it.
pub fn review_panel(world: &mut World) -> crate::harness::Outcome<Option<crate::brick::Brick>> {
    use crate::phone::PhoneWorld;
    world.open()?;
    world.wait_until(
        |w| PhoneWorld::find(w, "pullRequestReviewPanel").is_some(),
        |w| {
            format!(
                "the pull request's review; the screen says: {}",
                w.texts().join(" | ")
            )
        },
    )?;
    world.let_popups_settle()?;
    Ok(phone::root(world.engine()).map(crate::brick::Brick::over))
}

/// The Scheduled Tasks page, as the phone shows it: the settings route the
/// scenario opened, in the phone's Settings screen at its size.
pub fn scheduled_tasks_page(world: &mut World) -> crate::harness::Outcome {
    use crate::phone::PhoneWorld;
    world.open()?;
    world.wait_until(
        |w| PhoneWorld::find(w, "scheduledTasksSettings").is_some(),
        |w| {
            format!(
                "the phone's Scheduled Tasks; the screen says: {}",
                w.texts().join(" | ")
            )
        },
    )?;
    let page = PhoneWorld::item(world, "scheduledTasksSettings")?;
    world.part::<crate::brick::Shown>().0 = Some(crate::brick::Brick::over(page));
    Ok(())
}

/// The phone's own composer, when its thread screen is already open.
pub fn composer_now(world: &World) -> Option<crate::brick::Brick> {
    use crate::phone::PhoneWorld;
    if !world.is_open() {
        return None;
    }
    PhoneWorld::find(world, "composer").map(crate::brick::Brick::over)
}

/// The phone's own composer, inside its thread screen and at the phone's
/// size (`optionsInModelControl: false`), when the phone is paired.
pub fn composer(world: &mut World) -> crate::harness::Outcome<Option<crate::brick::Brick>> {
    use crate::phone::PhoneWorld;
    let paired = world.state("pairing")["phase"] == "paired";
    if !world.is_open() && !paired {
        return Ok(None);
    }
    let item = |w: &World| PhoneWorld::find(w, "composer");
    let screen = |w: &World| format!("the screen says: {}", w.texts().join(" | "));
    world.open()?;
    world.wait_until(
        |w| item(w).is_some(),
        |w| format!("the phone's composer; {}", screen(w)),
    )?;
    Ok(item(world).map(crate::brick::Brick::over))
}

/// The window the plugin steps look in: the phone's own root, paired with
/// the scenario's MC and at the phone's size, so a page shows in the
/// layout the phone has room for.
pub fn plugin_window(world: &mut World) -> crate::harness::Outcome<Option<crate::brick::Brick>> {
    use crate::phone::PhoneWorld;
    if world.state("pairing")["phase"] == "paired" {
        // Connected already (a Background): the phone opens on its own
        // environment, with nothing left to pair.
        world.open()?;
    } else {
        phone::pairing::pair_with_environment(world, true)?;
    }
    Ok(phone::root(world.engine()).map(crate::brick::Brick::over))
}

/// The phone is paired with the MC of the machine named `label`, on its
/// thread list.
pub fn connect_to(world: &mut World, label: &str) -> crate::harness::Outcome {
    world.mc.label = label.to_owned();
    phone::pairing::pair_with_environment(world, true)
}

/// The system opens the phone with the `hal-c2:` link `url`
/// (main.rs's `notifications::open_link`).
pub fn open_link(world: &mut World, url: &str) -> crate::harness::Outcome {
    use crate::phone::PhoneWorld;
    world.follow_link(url)?;
    world.sync()
}
