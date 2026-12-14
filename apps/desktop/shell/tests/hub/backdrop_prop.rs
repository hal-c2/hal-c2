//! Reduce Transparency against the theme as a state machine: the system's
//! preference turned on and off, interleaved with theme.json written (its
//! window's transparency, blur, liquid glass and opacity), removed, and
//! the look turning light or dark. While the preference is on the window is
//! solid and asks for no backdrop; once it is off it has what the file
//! asks again, whatever happened in between.

use std::num::NonZeroU32;
use std::sync::mpsc;
use std::time::{Duration, Instant};

use hal_c2_shell::Launch;
use hal_c2_shell::controllers::theme::{Mode, Themes};
use ljos::prelude::{ObjectId, Platform};
use ljos::window::raw_window_handle::{
    DisplayHandle, HandleError, HasDisplayHandle, HasWindowHandle, RawDisplayHandle,
    RawWindowHandle, WindowHandle, XcbDisplayHandle, XcbWindowHandle,
};
use proptest::prelude::*;
use serde_json::json;
use tempfile::TempDir;

use crate::Hub;

const OPACITIES: [f64; 3] = [1.0, 0.9, 0.75];

#[derive(Clone, Copy, Debug, PartialEq)]
struct Window {
    transparent: bool,
    blur: bool,
    glass: bool,
    opacity: f64,
}

#[derive(Clone, Debug)]
enum Op {
    Reduce(bool),
    Write(Window),
    Remove,
    Dark(bool),
}

fn op() -> impl Strategy<Value = Op> {
    let window = (
        any::<bool>(),
        any::<bool>(),
        any::<bool>(),
        proptest::sample::select(&OPACITIES[..]),
    )
        .prop_map(|(transparent, blur, glass, opacity)| Window {
            transparent,
            blur,
            glass,
            opacity,
        });
    prop_oneof![
        3 => any::<bool>().prop_map(Op::Reduce),
        3 => window.prop_map(Op::Write),
        1 => Just(Op::Remove),
        1 => any::<bool>().prop_map(Op::Dark),
    ]
}

/// A window as a host hands it over, of an X server that is not there: the
/// shell's hook never uses the handles.
struct Opened;

impl HasWindowHandle for Opened {
    fn window_handle(&self) -> Result<WindowHandle<'_>, HandleError> {
        let id = NonZeroU32::new(7).expect("not zero");
        let raw = RawWindowHandle::Xcb(XcbWindowHandle::new(id));
        // SAFETY: the handle names no live window, and nothing uses it.
        Ok(unsafe { WindowHandle::borrow_raw(raw) })
    }
}

impl HasDisplayHandle for Opened {
    fn display_handle(&self) -> Result<DisplayHandle<'_>, HandleError> {
        let raw = RawDisplayHandle::Xcb(XcbDisplayHandle::new(None, 0));
        // SAFETY: as for the window handle.
        Ok(unsafe { DisplayHandle::borrow_raw(raw) })
    }
}

struct World {
    hub: Hub,
    dir: TempDir,
    window: ObjectId,
    woken: mpsc::Receiver<()>,
    /// Each write names the file anew, to know when it is read.
    written: usize,
    reduced: bool,
    file: Option<Window>,
}

impl World {
    fn new() -> World {
        let dir = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let hub = Hub::with(Launch {
            config_dir: Some(dir.path().to_owned()),
            ..Launch::default()
        });
        let (wake, woken) = mpsc::channel();
        hal_c2_shell::theme::set_wake(&hub.engine, move || {
            let _ = wake.send(());
        });
        // The shell's window, as the host opens it.
        let window = hub
            .engine
            .create_by_name("QtQuick", "Window", None)
            .expect("a window");
        Platform::of(&hub.engine).native_window_opened(&hub.engine, Some(window), &Opened);
        World {
            hub,
            dir,
            window,
            woken,
            written: 0,
            reduced: false,
            file: None,
        }
    }

    fn theme(&self, name: &str) -> String {
        let obj = self
            .hub
            .engine
            .singleton::<hal_c2_shell::theme::ThemeStore>()
            .unwrap();
        self.hub
            .engine
            .to_js_string(&self.hub.engine.read_by_name(obj, name))
            .to_string()
    }

    /// Waits for the watcher to see theme.json change and reloads it, as
    /// the shell's loop does, until `until` holds.
    fn delivered(&self, until: impl Fn(&World) -> bool) {
        let deadline = Instant::now() + Duration::from_secs(30);
        while !until(self) {
            let left = deadline.saturating_duration_since(Instant::now());
            self.woken
                .recv_timeout(left)
                .expect("the watcher never woke the shell for theme.json changing");
            hal_c2_shell::theme::deliver(&self.hub.engine);
        }
    }

    fn step(&mut self, op: Op) {
        let path = self.dir.path().join("theme.json");
        match op {
            Op::Reduce(reduced) => {
                ljos::testing::update_system_prefs(&self.hub.engine, |p| {
                    p.reduced_transparency = reduced;
                });
                self.reduced = reduced;
            }
            Op::Write(window) => {
                self.written += 1;
                let name = format!("written {}", self.written);
                let file = json!({
                    "name": name,
                    "window": {
                        "transparent": window.transparent,
                        "blur": window.blur,
                        "liquidGlass": window.glass,
                        "opacity": window.opacity,
                    },
                });
                std::fs::write(&path, file.to_string()).unwrap();
                self.delivered(|w| w.theme("name") == name);
                self.file = Some(window);
            }
            Op::Remove => {
                if self.file.take().is_some() {
                    std::fs::remove_file(&path).unwrap();
                    self.delivered(|w| w.theme("loaded") == "false");
                }
            }
            Op::Dark(dark) => {
                let mode = if dark { Mode::Dark } else { Mode::Light };
                self.hub
                    .with_controller::<Themes, _>(|t, e| assert!(t.set_mode(e, mode)));
            }
        }
    }

    fn check(&self) {
        let shown = self.file.filter(|_| !self.reduced);
        let asks = |f: fn(&Window) -> bool| shown.as_ref().is_some_and(f).to_string();
        assert_eq!(self.theme("windowTransparent"), asks(|w| w.transparent));
        assert_eq!(self.theme("windowBlur"), asks(|w| w.blur));
        assert_eq!(self.theme("windowLiquidGlass"), asks(|w| w.glass));
        let opacity = shown.map_or(1.0, |w| w.opacity);
        assert_eq!(self.theme("windowOpacity"), opacity.to_string());
        // Window.NoBackdrop, BlurBackdrop, GlassBackdrop.
        let backdrop = match shown {
            Some(w) if w.transparent && w.blur => {
                if w.glass {
                    2.0
                } else {
                    1.0
                }
            }
            _ => 0.0,
        };
        let drawn = self
            .hub
            .engine
            .read_by_name(self.window, "backdrop")
            .to_number();
        assert_eq!(drawn, backdrop, "the window's backdrop");
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 32, ..ProptestConfig::default() })]

    #[test]
    fn reduce_transparency_makes_the_window_solid_until_it_is_off(
        ops in proptest::collection::vec(op(), 1..16),
    ) {
        let mut world = World::new();
        world.check();
        for op in ops {
            world.step(op);
            world.check();
        }
    }
}
