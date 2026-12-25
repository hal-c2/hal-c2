//! What a control needs to be read, as a state machine: the interface size
//! and the system's text scale changed, light or dark chosen or left to the
//! system, the system changing its scheme and its text scale at once, and
//! themes saved, in any order. A control and a line of text always have the
//! room their text needs now, and a control's outline and hint read on the
//! surfaces drawn now, not on those of the theme before.

use hal_c2_shell::Launch;
use hal_c2_shell::controllers::settings::Settings;
use hal_c2_shell::controllers::theme::{Mode, Themes};
use hal_c2_shell::theme::{ThemeStore, drawn_color};
use ljos::prelude::{Color, ColorScheme, Value};
use proptest::prelude::*;
use serde_json::json;
use tempfile::TempDir;

use crate::Hub;

const SCALES: [f64; 4] = [1.0, 1.25, 1.5, 2.0];
/// Canvases of a saved theme, and whether it is a dark one.
const CANVASES: [(&str, bool); 4] = [
    ("#ffffff", false),
    ("#efe9dc", false),
    ("#101010", true),
    ("#203040", true),
];
/// The heights at the default size, and the line of text in them.
const HEIGHTS: [(&str, f64); 4] = [("sm", 24.0), ("md", 28.0), ("lg", 32.0), ("xl", 36.0)];
const LINE: f64 = 18.0;
/// The type steps' sizes and line heights at the default size.
const STEPS: [(&str, f64, f64); 6] = [
    ("caption", 11.0, 16.0),
    ("meta", 12.0, 16.0),
    ("body", 13.0, 18.0),
    ("prose", 14.0, 22.0),
    ("title", 16.0, 22.0),
    ("display", 24.0, 30.0),
];

#[derive(Clone, Debug)]
enum Op {
    Size(i32),
    SystemScale(f64),
    /// One change of the system's settings, as its settings app reports it.
    System(f64, bool),
    /// Light, dark or, for none, as the system is.
    Mode(Option<bool>),
    Save(usize),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        (12..=20).prop_map(Op::Size),
        proptest::sample::select(&SCALES[..]).prop_map(Op::SystemScale),
        (proptest::sample::select(&SCALES[..]), any::<bool>())
            .prop_map(|(scale, dark)| Op::System(scale, dark)),
        any::<Option<bool>>().prop_map(Op::Mode),
        (0..CANVASES.len()).prop_map(Op::Save),
    ]
}

struct World {
    hub: Hub,
    /// Holds the preferences: without a file to save to, no choice takes.
    _dir: TempDir,
    size: i32,
    system: f64,
}

impl World {
    fn new() -> World {
        let dir = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let hub = Hub::with(Launch {
            config_dir: Some(dir.path().to_owned()),
            ..Launch::default()
        });
        World {
            hub,
            _dir: dir,
            size: 16,
            system: 1.0,
        }
    }

    fn step(&mut self, op: Op) {
        let engine = &self.hub.engine;
        match op {
            Op::Size(size) => {
                let settings = Settings::of(engine);
                settings.set(engine, "fontSizeInterface", json!(size));
                assert_eq!(settings.device_error(), "");
                self.size = size;
            }
            Op::SystemScale(scale) => {
                ljos::testing::update_system_prefs(engine, |p| p.font_scale = scale);
                self.system = scale;
            }
            Op::System(scale, dark) => {
                ljos::testing::update_system_prefs(engine, |p| {
                    p.font_scale = scale;
                    p.color_scheme = if dark {
                        ColorScheme::Dark
                    } else {
                        ColorScheme::Light
                    };
                });
                self.system = scale;
            }
            Op::Mode(dark) => {
                let mode = match dark {
                    None => Mode::System,
                    Some(true) => Mode::Dark,
                    Some(false) => Mode::Light,
                };
                self.hub
                    .with_controller::<Themes, _>(|t, e| assert!(t.set_mode(e, mode)));
            }
            Op::Save(at) => {
                let (canvas, dark) = CANVASES[at];
                let draft = json!({
                    "id": "", "label": "Mine",
                    "appearance": if dark { "dark" } else { "light" },
                    "colors": {"canvas": canvas},
                });
                let draft = draft.as_object().cloned().unwrap();
                let id = self
                    .hub
                    .with_controller::<Themes, _>(|t, e| t.save_custom(e, &draft));
                assert!(!id.is_empty(), "the theme was not saved");
            }
        }
    }

    fn control(&self, name: &str) -> f64 {
        let engine = &self.hub.engine;
        let theme = engine.singleton::<ThemeStore>().unwrap();
        let control = engine.read_by_name(theme, "control");
        let control = control.as_object().expect("Theme.control");
        engine.read_by_name(control, name).to_number()
    }

    /// `Theme.type.<name>`'s size and line height.
    fn step_of(&self, name: &str) -> (f64, f64) {
        let engine = &self.hub.engine;
        let theme = engine.singleton::<ThemeStore>().unwrap();
        let ramp = engine.read_by_name(theme, "type");
        let step = engine.read_by_name(ramp.as_object().expect("Theme.type"), name);
        let step = step.as_object().expect(name);
        let n = |property| engine.read_by_name(step, property).to_number();
        (n("size"), n("lineHeight"))
    }

    fn drawn(&self, role: &str) -> Color {
        drawn_color(&self.hub.engine, role).expect(role)
    }

    fn check(&self) {
        // The bricks and the components both draw the theme chosen last.
        let engine = &self.hub.engine;
        let theme = engine.singleton::<ThemeStore>().unwrap();
        let shown = engine.to_js_string(&engine.read_by_name(theme, "appearance"));
        assert_eq!(&*shown, self.hub.published("theme")["appearance"]);
        let design = engine
            .singleton_by_name("Ljos.Design", "Colors")
            .expect("Ljos.Design's Colors");
        let canvas = match engine.read_by_name(design, "canvas") {
            Value::Color(canvas) => canvas,
            other => panic!("the canvas of Ljos.Design is {other:?}"),
        };
        assert_eq!(canvas, self.drawn("canvas"), "the canvas of Ljos.Design");
        let line = (LINE * f64::from(self.size) / 16.0 * self.system).round();
        for (name, height) in HEIGHTS {
            let wanted = height + (line - LINE).max(0.0);
            assert_eq!(self.control(name), wanted, "Theme.control.{name}");
        }
        // The size leaves the system's factor out: Ljós draws text at it.
        let scale = f64::from(self.size) / 16.0;
        for (name, size, line_height) in STEPS {
            let wanted = (
                (size * scale).round(),
                (line_height * scale * self.system).round(),
            );
            assert_eq!(self.step_of(name), wanted, "Theme.type.{name}");
        }
        for (role, ratio) in [("input", 3.0), ("placeholder", 4.5)] {
            for around in ["canvas", "inputSurface"] {
                let got = contrast(self.drawn(role), self.drawn(around));
                assert!(got >= ratio, "{role} on {around} is {got:.2} to 1");
            }
        }
    }
}

fn contrast(a: Color, b: Color) -> f64 {
    let luminance = |color: Color| {
        let channel = |c: f64| {
            if c <= 0.04045 {
                c / 12.92
            } else {
                ((c + 0.055) / 1.055).powf(2.4)
            }
        };
        let [r, g, b, _] = color.to_rgba_f();
        0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b)
    };
    let (a, b) = (luminance(a), luminance(b));
    (a.max(b) + 0.05) / (a.min(b) + 0.05)
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 64, ..ProptestConfig::default() })]

    #[test]
    fn controls_fit_their_text_and_read_whatever_changed_before(
        ops in proptest::collection::vec(op(), 1..20),
    ) {
        let mut world = World::new();
        world.check();
        for op in ops {
            world.step(op);
            world.check();
        }
    }
}
