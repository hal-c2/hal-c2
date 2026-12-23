//! Pictures of the desktop app taken from its command line (features/desktop/
//! shell-host.feature): of a start that fails, of the user's own layout and
//! of a busy app. The capture and the exit code are main.rs's, so these run
//! the built `hal-c2-ljos` itself (no window: `--screenshot` draws offscreen,
//! `--render` without one) with a home of its own. desktop-qt's ScreenshotSteps.cpp.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::Duration;

use crate::harness::{Outcome, Steps};
use crate::world::World;
use crate::{expect, fail};

/// The last run of the app: what it said, how it quit and its picture.
#[derive(Default)]
struct Shot {
    origin: String,
    log: String,
    exit_code: Option<i32>,
    exited: bool,
    shot: PathBuf,
}

const LIMIT: Duration = Duration::from_secs(60);

/// The colour the user's layout fills the window with.
const FILL: [u8; 4] = [0x12, 0x9a, 0x56, 0xff];
const FILLED: &str = "import QtQuick\nWindow { visible: true; color: \"#129a56\" }\n";
const BROKEN: &str = "import QtQuick\nWindow { Nonsense {} }\n";

/// The run's home, made: every file the app keeps goes under it, never the
/// user's.
fn home(world: &World) -> Outcome<PathBuf> {
    let home = world.home_dir().join("screenshot-home");
    if std::fs::create_dir_all(home.join("shell")).is_err() {
        fail!("cannot make {}", home.display());
    }
    Ok(home)
}

/// Saves the user's `shell.qml`.
fn layout(world: &World, text: &str) -> Outcome {
    let file = home(world)?.join("shell/shell.qml");
    match std::fs::write(&file, text) {
        Ok(()) => Ok(()),
        Err(e) => fail!("{}: {e}", file.display()),
    }
}

/// Takes a screenshot named `name` of the app run with `args`.
fn take(world: &mut World, name: &str, args: &[&str]) -> Outcome {
    run(world, "--screenshot", name, args)
}

/// Runs the app with `args` until it quits, for a picture named `name`:
/// `how` is `--screenshot` or `--render`.
fn run(world: &mut World, how: &str, name: &str, args: &[&str]) -> Outcome {
    let home = home(world)?;
    let shot = home.join(name);
    let child = Command::new(crate::surface::DESKTOP_BIN)
        .arg("--home-dir")
        .arg(&home)
        .arg("--config-dir")
        .arg(home.join("shell"))
        .arg(how)
        .arg(&shot)
        .args(args)
        .env("HAL_C2_HOME", &home)
        .env_remove("HAL_C2_MC_ORIGIN")
        .env_remove("HAL_C2_MC_TOKEN")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn();
    let child = match child {
        Ok(child) => child,
        Err(e) => fail!("the desktop app did not start: {e}"),
    };
    let pid = child.id();
    let (done, answer) = mpsc::channel();
    std::thread::spawn(move || {
        let _ = done.send(child.wait_with_output());
    });
    let run = world.part::<Shot>();
    *run = Shot {
        origin: std::mem::take(&mut run.origin),
        shot,
        ..Shot::default()
    };
    match answer.recv_timeout(LIMIT) {
        Ok(Ok(output)) => {
            run.log = format!(
                "{}{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
            run.exited = true;
            run.exit_code = output.status.code();
            expect!(
                run.exit_code.is_some(),
                "the desktop app crashed; it said:\n{}",
                run.log
            );
            Ok(())
        }
        Ok(Err(e)) => fail!("the desktop app was not waited for: {e}"),
        Err(_) => {
            // The one process this step started, by the id it was given.
            let _ = Command::new("kill").args(["-9", &pid.to_string()]).status();
            fail!("the desktop app did not quit")
        }
    }
}

fn picture(shot: &Path) -> Outcome<image::RgbaImage> {
    match image::open(shot) {
        Ok(picture) => Ok(picture.to_rgba8()),
        Err(e) => fail!("no screenshot at {}: {e}", shot.display()),
    }
}

/// Every other pixel of every other row.
fn sampled(picture: &image::RgbaImage) -> impl Iterator<Item = [u8; 4]> + '_ {
    (0..picture.height())
        .step_by(2)
        .flat_map(move |y| (0..picture.width()).step_by(2).map(move |x| (x, y)))
        .map(|(x, y)| picture.get_pixel(x, y).0)
}

/// How many samples are unlike the one before them: text, icons and edges,
/// where a plain area of any colour counts for nothing.
fn drawn(picture: &image::RgbaImage) -> usize {
    let samples: Vec<_> = sampled(picture).collect();
    samples.windows(2).filter(|pair| pair[0] != pair[1]).count()
}

pub fn register(steps: &mut Steps) {
    steps.step(
        "the user starts the desktop app asking for a screenshot, with a pairing link for an MC that is not running",
        |world, _, _| {
            // A port nothing listens on: taken, then let go.
            let probe = match std::net::TcpListener::bind("127.0.0.1:0") {
                Ok(probe) => probe,
                Err(e) => fail!("{e}"),
            };
            let port = probe.local_addr().map(|a| a.port()).unwrap_or(0);
            drop(probe);
            let origin = format!("http://127.0.0.1:{port}");
            world.part::<Shot>().origin.clone_from(&origin);
            take(
                world,
                "shot.png",
                &["--pair", &format!("{origin}/pair#token=spent")],
            )
        },
    );
    steps.step(
        "the user's shell layout fills the window with one colour",
        |world, _, _| layout(world, FILLED),
    );
    steps.step("the user's shell layout does not load", |world, _, _| {
        layout(world, BROKEN)
    });
    steps.step(
        "the user takes a screenshot of the desktop app from the command line",
        |world, _, _| take(world, "shot.png", &[]),
    );
    steps.step(
        "a picture is taken of the desktop app with a working day's threads",
        |world, _, _| take(world, "busy.png", &["--load"]),
    );
    steps.step(
        "a picture is drawn without a window of the desktop app",
        |world, _, _| run(world, "--render", "drawn.png", &[]),
    );
    steps.step(
        "a picture is drawn without a window of a busy desktop app with a thread open",
        |world, _, _| {
            run(
                world,
                "--render",
                "thread.png",
                &[
                    "--load",
                    "--action",
                    r#"thread.open={"key":"env-audit:t1"}"#,
                ],
            )
        },
    );
    steps.step(
        "the picture shows the thread's conversation",
        |world, _, _| {
            let run = world.part::<Shot>();
            let picture = picture(&run.shot)?;
            // Beside the sidebar. A thread that never loaded draws about 120
            // edges there and an open one about 1000.
            let (width, height) = picture.dimensions();
            let right = image::imageops::crop_imm(&picture, width / 2, 0, width / 2, height);
            let edges = drawn(&right.to_image());
            expect!(
                edges > 400,
                "{edges} edges drawn where the thread is; the desktop app said:\n{}",
                run.log
            );
            Ok(())
        },
    );
    steps.step(
        "the screenshot is of the user's shell layout",
        |world, _, _| {
            let run = world.part::<Shot>();
            let picture = picture(&run.shot)?;
            expect!(
                sampled(&picture).all(|colour| colour == FILL),
                "the screenshot is not the layout's colour; the desktop app said:\n{}",
                run.log
            );
            Ok(())
        },
    );
    steps.step(
        "the desktop app says the shell layout did not load",
        |world, _, _| {
            let run = world.part::<Shot>();
            expect!(
                run.log.contains("did not load") && run.log.contains("Nonsense"),
                "the desktop app said:\n{}",
                run.log
            );
            // The built-in layout, saying so, is still drawn.
            expect!(
                drawn(&picture(&run.shot)?) > 0,
                "the screenshot is one flat colour"
            );
            Ok(())
        },
    );
    steps.step(
        "the picture shows more than one of the app with no MC does",
        |world, _, _| {
            let busy = drawn(&picture(&world.part::<Shot>().shot)?);
            let exit_code = world.part::<Shot>().exit_code;
            take(world, "idle.png", &[])?;
            let run = world.part::<Shot>();
            let idle = drawn(&picture(&run.shot)?);
            run.exit_code = exit_code;
            expect!(
                busy > idle + idle / 4,
                "{busy} edges drawn when busy, {idle} with no MC"
            );
            Ok(())
        },
    );
    steps.step("the desktop app quits without a failure", |world, _, _| {
        let run = world.part::<Shot>();
        expect!(
            run.exited && run.exit_code == Some(0),
            "the desktop app quit with {:?}; it said:\n{}",
            run.exit_code,
            run.log
        );
        Ok(())
    });
    steps.step(
        "the screenshot shows the desktop app saying it cannot reach the MC",
        |world, _, _| {
            let start = world.part::<Shot>();
            // What the window was told, then the capture of it.
            let told = start
                .log
                .find(&format!("no MC answered at {}", start.origin));
            let captured = start.log.find(&format!("wrote {}", start.shot.display()));
            expect!(
                told.is_some() && captured > told,
                "the desktop app said:\n{}",
                start.log
            );
            let shot = picture(&start.shot)?;
            expect!(
                shot.width() > 200 && shot.height() > 200,
                "no screenshot at {}",
                start.shot.display()
            );
            // The error is drawn over the window: more than its background.
            let colours: HashSet<_> = sampled(&shot).collect();
            expect!(colours.len() >= 3, "the screenshot is one flat colour");
            Ok(())
        },
    );
    steps.step(
        "the desktop app quits with a failure code",
        |world, _, _| {
            let start = world.part::<Shot>();
            expect!(
                start.exited && start.exit_code == Some(2),
                "the desktop app quit with {:?}",
                start.exit_code
            );
            Ok(())
        },
    );
    steps.step(
        r"the desktop app quits with exit code (\d+)",
        |world, c, _| {
            let run = world.part::<Shot>();
            expect!(
                run.exited && run.exit_code.map(|code| code.to_string()) == Some(c[0].clone()),
                "the desktop app quit with {:?}; it said:\n{}",
                run.exit_code,
                run.log
            );
            Ok(())
        },
    );
}
