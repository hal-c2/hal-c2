//! What makes the scenarios' app this surface's: the engine `World`
//! starts and how it starts the shell on it. The desktop's here; the phone
//! (apps/mobile/tests/features) shares world.rs and the steps with a
//! `surface.rs` of its own.

use std::rc::Rc;

use hal_c2_shell::Launch;
use hal_c2_shell::mc::Mc;
use ljos::App;
use ljos::prelude::Engine;

use crate::world::World;

/// This surface's name in features/ (`@desktop`, `@backlog-desktop`).
pub const NAME: &str = "desktop";

/// The desktop shell's crate (apps/desktop/shell), which the steps
/// find the checkout's files from.
pub const SHELL_DIR: &str = env!("CARGO_MANIFEST_DIR");

/// The desktop app's binary, which a step runs as the user does.
pub const DESKTOP_BIN: &str = env!("CARGO_BIN_EXE_hal-c2-ljos");

/// The test window's size until a brick gives it its own (Brick::new).
pub const WINDOW: (f64, f64) = (1280.0, 800.0);

/// The engine as main.rs builds it; en-US, as desktop-qt's World sets the
/// sidebar's locale.
pub fn engine() -> Engine {
    App::new("features")
        .locale("en_US")
        .register(hal_c2_shell::register)
        .build_engine()
}

/// What the desktop's launch adds to the world's: the shell runs its own
/// local MC, so local folders are its to open.
pub fn launch(launch: &mut Launch) {
    launch.allow_local_folder_import = true;
}

/// Starts the shell on `engine`, as main.rs does, for `_world`'s scenario.
pub fn start(_world: &World, engine: &Engine, launch: &Launch, connection: Rc<dyn Mc>) {
    hal_c2_shell::start(engine, launch, connection);
}

/// Once the app is running: nothing more on the desktop.
pub fn started(_world: &mut World) {}

/// The user is on the page `_page_id` of the open Space: on the desktop,
/// selecting it shows it. The phone's surface.rs puts it on its screen.
pub fn show_page(_world: &mut World, _page_id: &str) -> crate::harness::Outcome {
    Ok(())
}

/// The Files panel the surface's own screen shows, opened as its user
/// opens it; the desktop's steps show the panel as a brick instead.
pub fn files_panel(_world: &mut World) -> crate::harness::Outcome<Option<crate::brick::Brick>> {
    Ok(None)
}

/// Opens a Space search hit on the desktop: shows `SpacePage` at a bounded
/// height so scrolling can be verified, then dispatches `space.selectPage`
/// with the hit's `blockId` (matching `SpaceSidebar.qml`).
pub fn open_search_hit(
    world: &mut World,
    page_id: &str,
    block_id: &str,
) -> crate::harness::Outcome {
    let has_page = world
        .part::<crate::brick::Shown>()
        .0
        .and_then(|b| b.root(world))
        .map(|root| world.engine().read_by_name(root, "objectName"))
        == Some(ljos::prelude::Value::from("spacePage"));
    if !has_page {
        crate::brick::Brick::show(
            world,
            "import QtQuick\nimport HalC2.Bricks\nSpacePage { width: 900; height: 360 }\n",
            900.0,
            360.0,
        )?;
    }
    let mut payload = serde_json::json!({"pageId": page_id});
    if !block_id.is_empty() {
        payload["blockId"] = serde_json::json!(block_id);
    }
    world.dispatch("space.selectPage", payload)?;
    world.sync()
}

/// The Space page view the surface's own screen shows; the desktop's steps
/// show `SpacePage` as a brick instead.
pub fn space_page(_world: &mut World) -> crate::harness::Outcome<Option<crate::brick::Brick>> {
    Ok(None)
}

/// The pull request's review on the surface's own screen; the desktop's steps
/// show the panel as a brick instead.
pub fn review_panel(_world: &mut World) -> crate::harness::Outcome<Option<crate::brick::Brick>> {
    Ok(None)
}

/// The Scheduled Tasks page on screen, for what it tells the user: the
/// desktop shows the brick on its own; the phone's surface.rs finds it in
/// its Settings.
pub fn scheduled_tasks_page(world: &mut World) -> crate::harness::Outcome {
    crate::brick::Brick::show(
        world,
        "import QtQuick\nimport HalC2.Bricks\nScheduledTasksSettings {}\n",
        800.0,
        1200.0,
    )
}

/// The composer already on the surface's own screen; the desktop's steps
/// show the composer as a brick instead.
pub fn composer_now(_world: &World) -> Option<crate::brick::Brick> {
    None
}

/// The composer the surface's own screen shows, inside its thread screen
/// and at its size; the desktop's steps show the composer as a brick instead.
pub fn composer(_world: &mut World) -> crate::harness::Outcome<Option<crate::brick::Brick>> {
    Ok(None)
}

/// The window the plugin steps look in: none of the surface's own here,
/// so they show DefaultShell as the desktop app does.
pub fn plugin_window(_world: &mut World) -> crate::harness::Outcome<Option<crate::brick::Brick>> {
    Ok(None)
}

/// The client is connected to the MC of the machine named `label`.
pub fn connect_to(world: &mut World, label: &str) -> crate::harness::Outcome {
    world.mc.label = label.to_owned();
    if world.shell_subscriptions() == 0 {
        world.connect()?;
    }
    world.sync()
}

/// The system opens the app with the `hal-c2:` link `url`: on the
/// desktop what a later launch hands the running window (main.rs), which
/// opens it as a link clicked in the app is (`link.open`).
pub fn open_link(world: &mut World, url: &str) -> crate::harness::Outcome {
    let engine = world.engine().clone();
    hal_c2_shell::open_launched(&engine, &[url.to_owned()]);
    world.pump()?;
    world.sync()
}
