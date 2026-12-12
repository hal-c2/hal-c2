//! Scanning an environment's pairing code (features/mobile/
//! pairing-and-environments.feature), as mobile-qt's ScanSteps: the
//! scanner as the user reaches it from the pairing screen, with the camera
//! the scenario owns ([`FakeCamera`], which surface::start puts behind
//! `scan_camera`'s seam). A code is held up to it as a camera's frame of
//! the picture the desktop draws for the link, turned and small on a desk
//! full of other things. The frame goes to the preview's sink the scanner
//! handed the camera, as a device's would, and the scenario sees it there
//! before the scanner reads the code.

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::Duration;

use hal_c2_mobile::qr_reader::{Frame, FrameFormat};
use hal_c2_mobile::scan_camera::{
    Access, Answered, Failure as CameraFailure, OnFailed, OnFrame, ScanCamera, set_camera,
};
use hal_c2_shell::schedule::{self, Held};
use ljos::media::{VideoFrame, VideoFrameInput, YuvColour};
use ljos::prelude::{Engine, ObjectId, Value};
use qrcodegen::{QrCode, QrCodeEcc};

use crate::harness::{Outcome, Steps, show};
use crate::phone::notifications::{background, foreground};
use crate::phone::pairing::{own_link, seed_shop, thread_list};
use crate::phone::thread::thread_row;
use crate::phone::{PHONE, PhoneWorld};
use crate::world::World;
use crate::{expect, fail};

/// The device's camera as the scenario has it, mobile-qt's FakeCamera.
#[derive(Default)]
pub struct FakeCamera {
    /// What the system holds for the app.
    held: Cell<Access>,
    /// What the user answers when the system asks.
    answer: Cell<Option<Access>>,
    /// How often the app asked.
    asked: Cell<usize>,
    /// The question the user has not answered yet.
    asking: RefCell<Option<Answered>>,
    /// Why a start gives no picture.
    fault: Cell<Option<CameraFailure>>,
    /// Started and not stopped.
    in_use: Cell<bool>,
    /// Told the app it failed since it started.
    failed: Cell<bool>,
    on_frame: RefCell<Option<OnFrame>>,
    on_failed: RefCell<Option<OnFailed>>,
    /// The preview's sink the scanner handed the camera, and what feeds it.
    sink: Cell<Option<ObjectId>>,
    input: RefCell<Option<VideoFrameInput>>,
    failing: Held,
    /// Each start and stop begins a new run: a failure scheduled for an
    /// older one is dropped, as ScanCamera::start promises.
    run: Rc<Cell<u64>>,
    settings_opened: Cell<usize>,
}

impl FakeCamera {
    /// Giving the app frames.
    fn running(&self) -> bool {
        self.in_use.get() && !self.failed.get()
    }

    /// The user answers the system's question.
    fn reply(&self, engine: &Engine, access: Access) {
        self.held.set(access);
        let asking = self.asking.borrow_mut().take();
        if let Some(answered) = asking {
            answered(engine, access);
        }
    }

    /// The camera stops by itself.
    fn fail(&self, engine: &Engine, why: CameraFailure) {
        // The callback stops the camera, which takes the callbacks back:
        // hand it a clone, not the borrowed cell.
        let failed = self.on_failed.borrow().clone();
        if let Some(failed) = failed {
            self.failed.set(true);
            failed(engine, why);
        }
    }

    /// The frame on the preview's sink, as a camera's pictures are shown
    /// there beside what the decoder gets ([`FakeCamera::show`]).
    fn feed_sink(&self, frame: &Frame) -> Outcome {
        let Some(input) = self.input.borrow().clone() else {
            fail!("the scanner handed the camera no preview sink");
        };
        let (width, height) = (frame.width, frame.height);
        expect!(
            frame.format == FrameFormat::Nv12 && frame.planes.len() == 2,
            "a camera frame of {:?}",
            frame.format
        );
        let ((luma, luma_stride), (chroma, chroma_stride)) = (&frame.planes[0], &frame.planes[1]);
        let (half_width, half_height) = (width.div_ceil(2), height.div_ceil(2));
        let mut y = Vec::with_capacity(width * height);
        for row in 0..height {
            y.extend_from_slice(&luma[row * luma_stride..][..width]);
        }
        let (mut u, mut v) = (Vec::new(), Vec::new());
        for row in 0..half_height {
            let pairs = &chroma[row * chroma_stride..][..half_width * 2];
            u.extend(pairs.iter().step_by(2));
            v.extend(pairs.iter().skip(1).step_by(2));
        }
        let picture = match VideoFrame::yuv420(
            width as u32,
            height as u32,
            [y, u, v],
            YuvColour::default(),
        ) {
            Ok(picture) => picture,
            Err(e) => fail!("the camera's frame is no picture: {e}"),
        };
        if let Err(e) = input.send(picture) {
            fail!("the preview's sink takes no frame: {e}");
        }
        Ok(())
    }

    /// The frame to the scanner's decoder.
    fn show(&self, engine: &Engine, frame: Frame) {
        let on_frame = self.on_frame.borrow().clone();
        if let Some(on_frame) = on_frame {
            on_frame(engine, frame);
        }
    }
}

impl ScanCamera for FakeCamera {
    fn access(&self, _engine: &Engine) -> Access {
        self.held.get()
    }

    fn request_access(&self, engine: &Engine, answered: Answered) {
        self.asked.set(self.asked.get() + 1);
        // One that was told no for good answers at once.
        if let Some(answer) = self.answer.get() {
            self.held.set(answer);
            answered(engine, answer);
            return;
        }
        *self.asking.borrow_mut() = Some(answered);
    }

    fn start(&self, engine: &Engine, sink: Option<ObjectId>, on_frame: OnFrame, failed: OnFailed) {
        self.set_sink(engine, sink);
        self.in_use.set(true);
        self.failed.set(false);
        *self.on_frame.borrow_mut() = Some(on_frame);
        *self.on_failed.borrow_mut() = Some(failed.clone());
        self.run.set(self.run.get() + 1);
        // A camera that cannot start says so on a later turn, unless it
        // was stopped (or started again) first.
        if let Some(fault) = self.fault.get() {
            let (run, current) = (self.run.get(), self.run.clone());
            let timer = schedule::after(engine, "fake camera failed", None, Duration::ZERO, {
                move |engine| {
                    if current.get() == run {
                        failed(engine, fault);
                    }
                }
            });
            self.failing.hold(engine, timer);
        }
    }

    fn set_sink(&self, engine: &Engine, sink: Option<ObjectId>) {
        self.sink.set(sink);
        *self.input.borrow_mut() = sink.and_then(|sink| VideoFrameInput::new(engine, sink).ok());
    }

    fn stop(&self) {
        self.run.set(self.run.get() + 1);
        self.sink.set(None);
        *self.input.borrow_mut() = None;
        self.in_use.set(false);
        self.failed.set(false);
        *self.on_frame.borrow_mut() = None;
        *self.on_failed.borrow_mut() = None;
    }

    fn open_settings(&self, _engine: &Engine) {
        self.settings_opened.set(self.settings_opened.get() + 1);
    }
}

/// The scenario's camera and the window it looks through.
struct Scan {
    camera: Rc<FakeCamera>,
    size: (f64, f64),
}

impl Default for Scan {
    fn default() -> Self {
        Scan {
            camera: Rc::default(),
            size: PHONE,
        }
    }
}

fn camera(world: &mut World) -> Rc<FakeCamera> {
    world.part::<Scan>().camera.clone()
}

/// What surface::start gives the phone: the scenario's camera, let go of
/// by the app that had it before.
pub fn install(world: &mut World, engine: &Engine) {
    let camera = camera(world);
    camera.stop();
    camera.asking.borrow_mut().take();
    set_camera(engine, camera);
}

fn screen(world: &World) -> String {
    world.texts().join(" | ")
}

fn scanner(world: &World) -> serde_json::Value {
    world.state("scanner")
}

fn scanner_open(world: &World) -> bool {
    scanner(world)["open"] == true
}

/// The whole of the item is inside the window.
fn expect_on_screen(world: &mut World, object_name: &str) -> Outcome {
    world.pump()?;
    let item = world.item(object_name)?;
    let engine = world.engine();
    let (width, height) = (
        engine.read_by_name(item, "width").to_number(),
        engine.read_by_name(item, "height").to_number(),
    );
    let (x, y) = match engine.invoke_by_name(
        item,
        "mapToItem",
        &[Value::Null, Value::from(0.0), Value::from(0.0)],
    ) {
        Ok(Value::Point(point)) => (point.x, point.y),
        other => fail!("no place for {object_name}: {other:?}"),
    };
    let (screen_width, screen_height) = world.part::<Scan>().size;
    expect!(
        world.flag(item, "visible")
            && width > 0.0
            && height > 0.0
            && x >= 0.0
            && y >= 0.0
            && x + width <= screen_width + 0.5
            && y + height <= screen_height + 0.5,
        "{object_name} is not all on the {screen_width}x{screen_height} screen: it is {width}x{height} at {x},{y}"
    );
    Ok(())
}

/// The user asks to scan, from the pairing screen.
fn choose_to_scan(world: &mut World) -> Outcome {
    world.open()?;
    // An app opened again opens at a phone's size; the device is held as
    // the scenario said.
    let size = world.part::<Scan>().size;
    world.resize(size.0, size.1)?;
    world.touch("pairingScan")?;
    world.wait_until(
        |world| world.find("scanScreen").is_some(),
        |world| format!("the scanner; the screen says: {}", screen(world)),
    )
}

/// The scanner with its camera running, the user having allowed it when
/// the system asked.
fn scan(world: &mut World) -> Outcome {
    let camera = camera(world);
    if camera.running() {
        return Ok(());
    }
    choose_to_scan(world)?;
    world.pump()?;
    if camera.asking.borrow().is_some() {
        camera.reply(&world.engine().clone(), Access::Granted);
    }
    let running = camera.clone();
    world.wait_until(
        move |_| running.running(),
        |world| {
            format!(
                "the camera to run; the scanner is {} and the screen says: {}",
                show(&scanner(world)),
                screen(world)
            )
        },
    )?;
    // What it sees, the way back and what to point it at all fit the
    // window.
    expect_on_screen(world, "scanPreview")?;
    expect_on_screen(world, "back")?;
    expect_on_screen(world, "scanMessage")
}

/// A desk with no code on it, the same every time.
fn desk(width: usize, height: usize) -> Vec<u8> {
    let mut data = vec![0u8; width * height];
    let mut state = 7u32;
    let mut next = move || {
        state = state.wrapping_mul(1664525).wrapping_add(1013904223);
        (state >> 16) as usize
    };
    for y in 0..height {
        for x in 0..width {
            data[y * width + x] = (70 + (x + y) * 126 / (width + height)) as u8;
        }
    }
    for i in 0..60 {
        let (x, y) = (next() % width, next() % height);
        let (w, h) = (8 + next() % (width / 5), 8 + next() % (height / 5));
        let value = (next() % 256) as u8;
        if i % 3 != 0 {
            for yy in y..(y + h).min(height) {
                for xx in x..(x + w).min(width) {
                    data[yy * width + xx] = value;
                }
            }
        }
    }
    data
}

/// A camera's frame of the desk with `text`'s code on a screen: `side`
/// pixels across, turned by `degrees`, off the picture's middle, drawn
/// smooth (mobile-qt's camera::sees).
fn sees(text: &str, (width, height): (usize, usize), side: usize, degrees: f32) -> Frame {
    let code = QrCode::encode_text(text, QrCodeEcc::Medium).expect("a code for the text");
    let modules = code.size() as usize;
    let quiet = 4usize;
    let span = (modules + quiet * 2) as f32;
    let mut picture = desk(width, height);
    let (cx, cy) = (width as f32 * 0.58, height as f32 * 0.46);
    let (sin, cos) = degrees.to_radians().sin_cos();
    let scale = side as f32 / span;
    for y in 0..height {
        for x in 0..width {
            // Four samples a pixel, averaged: the smooth turn.
            let (mut sum, mut inside) = (0u32, 0u32);
            for (ox, oy) in [(0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75)] {
                let (dx, dy) = (x as f32 + ox - cx, y as f32 + oy - cy);
                let u = (dx * cos + dy * sin) / scale + span / 2.0;
                let v = (-dx * sin + dy * cos) / scale + span / 2.0;
                if u >= 0.0 && v >= 0.0 && u < span && v < span {
                    inside += 1;
                    let (mx, my) = (u as i32 - quiet as i32, v as i32 - quiet as i32);
                    let dark = (0..modules as i32).contains(&mx)
                        && (0..modules as i32).contains(&my)
                        && code.get_module(mx, my);
                    sum += if dark { 0 } else { 255 };
                }
            }
            if inside > 0 {
                let held = picture[y * width + x] as u32 * (4 - inside);
                picture[y * width + x] = ((sum + held) / 4) as u8;
            }
        }
    }
    Frame {
        format: FrameFormat::Nv12,
        width,
        height,
        planes: vec![(picture, width), (vec![128; width * height / 2], width)],
    }
}

/// What the scanner's camera sees, held up to it: the frame shows on the
/// preview's sink (`scanPreview`'s own, the one the scanner handed the
/// camera), and only once it does is it given to the decoder.
fn hold_up(world: &mut World, frame: Frame) -> Outcome {
    let camera = camera(world);
    // The screen makes its preview after the camera has started.
    let handed = camera.clone();
    world.wait_until(
        move |_| handed.sink.get().is_some(),
        |_| "the scanner to hand the camera the preview's sink".into(),
    )?;
    camera.feed_sink(&frame)?;
    let Some(sink) = camera.sink.get() else {
        fail!("the scanner handed the camera no preview sink");
    };
    let preview = world.item("scanPreview")?;
    let previewed = world.engine().read_by_name(preview, "videoSink");
    expect!(
        previewed.as_object() == Some(sink),
        "the camera's sink is not scanPreview's own"
    );
    let size = format!("QSizeF({}, {})", frame.width, frame.height);
    let engine = world.engine().clone();
    world.wait_until(
        move |_| {
            engine
                .to_js_string(&engine.read_by_name(sink, "videoSize"))
                .to_string()
                == size
        },
        |_| "the frame to show on scanPreview's sink".into(),
    )?;
    camera.show(&world.engine().clone(), frame);
    Ok(())
}

fn link(world: &World) -> String {
    world
        .peek_part::<crate::phone::Phone>()
        .map(|p| p.link.clone())
        .unwrap_or_default()
}

/// The scanner's camera's way to the system's settings, which
/// notifications' "offered to open the system settings" step takes when
/// the scanner is the screen.
pub fn offered_settings(world: &mut World) -> Outcome {
    expect_on_screen(world, "scanSettings")?;
    world.touch("scanSettings")?;
    let camera = camera(world);
    world.wait_until(
        move |_| camera.settings_opened.get() == 1,
        |_| "the system's settings for the app".into(),
    )
}

fn failed_text(world: &World) -> Outcome<String> {
    let said = world.item("scanFailed")?;
    Ok(world.text_of(said, "text"))
}

pub fn register(steps: &mut Steps) {
    steps.surface_step(
        "the app runs on (a phone on its side|a tablet|a tablet held upright)",
        |world, c, _| {
            let size = match c[0].as_str() {
                "a phone on its side" => (915.0, 412.0),
                "a tablet" => (1280.0, 800.0),
                _ => (800.0, 1280.0),
            };
            world.open()?;
            world.part::<Scan>().size = size;
            world.resize(size.0, size.1)
        },
    );

    steps.surface_step("an environment shows a pairing code", |world, _, _| {
        seed_shop(world);
        let link = own_link(world);
        world.phone().link = link;
        Ok(())
    });

    steps.surface_step("the user scans the code", |world, _, _| {
        scan(world)?;
        let link = link(world);
        let camera = camera(world);
        hold_up(world, sees(&link, (1280, 720), 250, 97.0))?;
        world.wait_until(
            |world| !scanner_open(world),
            |world| {
                format!(
                    "the code to be read; the scanner is {} and the screen says: {}",
                    show(&scanner(world)),
                    screen(world)
                )
            },
        )?;
        // The camera's work is done.
        expect!(!camera.running(), "the camera is still running");
        world.wait_until(
            |world| world.find("scanScreen").is_none(),
            |_| "the scanner to leave the screen".into(),
        )
    });

    steps.surface_step("its threads start loading", |world, _, _| {
        world.wait_until(
            |world| show(&world.state("sidebar")).contains("Tax line"),
            |world| {
                format!(
                    "the environment's threads; the thread list is {}",
                    show(&world.state("sidebar"))
                )
            },
        )
    });

    steps.surface_step("the environment's threads are listed", |world, _, _| {
        world.wait_until(
            |world| world.state("pairing")["phase"] == "paired",
            |world| format!("the device to pair; it says: {}", screen(world)),
        )?;
        thread_list(world)?;
        thread_row(world, "Tax line").map(drop)
    });

    steps.surface_step(
        "the app has not been granted camera access",
        |world, _, _| {
            let camera = camera(world);
            expect!(
                camera.held.get() == Access::Undetermined && camera.asked.get() == 0,
                "the app was asked about the camera before"
            );
            Ok(())
        },
    );

    steps.surface_step("the user chooses to scan a pairing code", |world, _, _| {
        choose_to_scan(world)
    });

    steps.surface_step("the phone asks for camera access", |world, _, _| {
        let camera = camera(world);
        let asking = camera.clone();
        world.wait_until(
            move |_| asking.asking.borrow().is_some(),
            |world| {
                format!(
                    "the system's question; the scanner is {}",
                    show(&scanner(world))
                )
            },
        )?;
        expect!(
            camera.asked.get() == 1,
            "the phone asked {} times",
            camera.asked.get()
        );
        // Nothing is seen before the user answers.
        expect!(
            !camera.running(),
            "the camera runs before the user allowed it"
        );
        Ok(())
    });

    // Asked again, the system answers for the user.
    steps.surface_step("the user has denied camera access", |world, _, _| {
        let camera = camera(world);
        camera.held.set(Access::Denied);
        camera.answer.set(Some(Access::Denied));
        Ok(())
    });

    steps.surface_step("the user is told camera access is needed", |world, _, _| {
        world.wait_until(
            |world| world.find("scanDenied").is_some(),
            |world| format!("the word on access; the screen says: {}", screen(world)),
        )?;
        let said = world.item("scanDenied")?;
        let said = world.text_of(said, "text");
        expect!(
            said.starts_with("HAL-C2 needs the camera"),
            "the screen says: {}",
            screen(world)
        );
        expect!(
            !camera(world).running(),
            "the camera runs without the user's leave"
        );
        expect_on_screen(world, "scanDenied")
    });

    steps.surface_step(
        "the user scans a code that does not contain a pairing link",
        |world, _, _| {
            scan(world)?;
            hold_up(
                world,
                sees("https://example.com/menu?table=12", (1280, 720), 250, 20.0),
            )?;
            world.wait_until(
                |world| {
                    scanner(world)["message"]
                        .as_str()
                        .is_some_and(|m| !m.is_empty())
                },
                |world| {
                    format!(
                        "the code to be read; the scanner is {}",
                        show(&scanner(world))
                    )
                },
            )
        },
    );

    steps.surface_step(
        "the user is told the code is not a valid pairing code",
        |world, _, _| {
            let said = world.item("scanMessage")?;
            let said = world.text_of(said, "text");
            expect!(
                said.starts_with("That is not a HAL-C2 pairing code."),
                "the screen says: {}",
                screen(world)
            );
            expect_on_screen(world, "scanMessage")
        },
    );

    steps.surface_step("the scanner keeps looking", |world, _, _| {
        expect!(
            scanner_open(world) && camera(world).running(),
            "the scanner is {}",
            show(&scanner(world))
        );
        world.item("scanPreview").map(drop)
    });

    steps.surface_step("the user is scanning for a pairing code", |world, _, _| {
        scan(world)
    });

    steps.surface_step(
        "the user leaves the scanner by (its back button|the system's back)",
        |world, c, _| {
            if c[0] == "its back button" {
                world.touch("back")?;
            } else {
                world.back()?;
            }
            world.wait_until(
                |world| world.find("scanScreen").is_none(),
                |world| format!("the scanner to go; the screen says: {}", screen(world)),
            )
        },
    );

    steps.surface_step("the user switches to another app", |world, _, _| {
        background(world)
    });

    steps.surface_step(
        "the user switches to another app and back",
        |world, _, _| {
            background(world)?;
            expect!(
                !camera(world).running(),
                "the camera runs behind another app"
            );
            foreground(world)
        },
    );

    steps.surface_step("the camera is off", |world, _, _| {
        let camera = camera(world);
        let off = camera.clone();
        // The scanner lets go of it as the screen goes, the app goes
        // behind another, or the camera fails.
        world.wait_until(
            move |_| !off.in_use.get(),
            |world| {
                format!(
                    "the app to let go of the camera; the scanner is {}",
                    show(&scanner(world))
                )
            },
        )
    });

    steps.surface_step("the user has allowed camera access", |world, _, _| {
        camera(world).held.set(Access::Granted);
        Ok(())
    });

    steps.surface_step("another app is using the camera", |world, _, _| {
        camera(world).fault.set(Some(CameraFailure::Stopped));
        Ok(())
    });

    steps.surface_step("the device has no camera", |world, _, _| {
        camera(world).fault.set(Some(CameraFailure::NoCamera));
        Ok(())
    });

    steps.surface_step(
        "another app (?:takes|has taken) the camera",
        |world, _, _| {
            let camera = camera(world);
            camera.fail(&world.engine().clone(), CameraFailure::Stopped);
            world.wait_until(
                |world| world.find("scanFailed").is_some(),
                |world| format!("the word on the camera; the screen says: {}", screen(world)),
            )
        },
    );

    steps.surface_step(
        "the user is told (the camera cannot be used|the device has no camera)",
        |world, c, _| {
            world.wait_until(
                |world| world.find("scanFailed").is_some(),
                |world| format!("the word on the camera; the screen says: {}", screen(world)),
            )?;
            let said = failed_text(world)?;
            let expected = if c[0] == "the device has no camera" {
                "This device has no camera."
            } else {
                "The camera cannot be used right now."
            };
            expect!(
                said.starts_with(expected),
                "the screen says: {}",
                screen(world)
            );
            expect_on_screen(world, "scanFailed")?;
            // In the place of a preview with nothing in it, and of what to
            // point the camera at.
            expect!(
                world.find("scanPreview").is_none() && world.find("scanMessage").is_none(),
                "the screen says: {}",
                screen(world)
            );
            // The way back to entering the link is still there.
            expect_on_screen(world, "back")
        },
    );

    // The other app has let go of it by now.
    steps.surface_step("the user tries the camera again", |world, _, _| {
        camera(world).fault.set(None);
        expect_on_screen(world, "scanRetry")?;
        world.touch("scanRetry")
    });

    steps.surface_step("the scanner is looking again", |world, _, _| {
        let camera = camera(world);
        let running = camera.clone();
        world.wait_until(
            move |_| running.running(),
            |world| {
                format!(
                    "the camera to run; the scanner is {}",
                    show(&scanner(world))
                )
            },
        )?;
        world.item("scanPreview").map(drop)
    });
}
