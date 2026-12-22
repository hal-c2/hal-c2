//! What a control needs to be read, as a state machine: the interface size
//! and the system's text scale changed, light or dark chosen and themes
//! saved, in any order. A control always has the room its text has now, and
//! its outline and hint read on the surfaces drawn now, not on those of the
//! theme before.

use hal_c2_shell::controllers::settings::Settings;
use hal_c2_shell::controllers::theme::{Mode, Themes};
use hal_c2_shell::theme::{ThemeStore, drawn_color};
use ljos::prelude::Color;
use proptest::prelude::*;
use serde_json::json;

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

#[derive(Clone, Debug)]
enum Op {
    Size(i32),
    SystemScale(f64),
    Dark(bool),
    Save(usize),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        (12..=20).prop_map(Op::Size),
        proptest::sample::select(&SCALES[..]).prop_map(Op::SystemScale),
        any::<bool>().prop_map(Op::Dark),
        (0..CANVASES.len()).prop_map(Op::Save),
    ]
}

struct World {
    hub: Hub,
    size: i32,
    system: f64,
}

impl World {
    fn step(&mut self, op: Op) {
        let engine = &self.hub.engine;
        match op {
            Op::Size(size) => {
                Settings::of(engine).set(engine, "fontSizeInterface", json!(size));
                self.size = size;
            }
            Op::SystemScale(scale) => {
                ljos::testing::update_system_prefs(engine, |p| p.font_scale = scale);
                self.system = scale;
            }
            Op::Dark(dark) => {
                let mode = if dark { Mode::Dark } else { Mode::Light };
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
                self.hub
                    .with_controller::<Themes, _>(|t, e| t.save_custom(e, &draft));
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

    fn drawn(&self, role: &str) -> Color {
        drawn_color(&self.hub.engine, role).expect(role)
    }

    fn check(&self) {
        let line = (LINE * f64::from(self.size) / 16.0 * self.system).round();
        for (name, height) in HEIGHTS {
            let wanted = height + (line - LINE).max(0.0);
            assert_eq!(self.control(name), wanted, "Theme.control.{name}");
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
        let hub = Hub::new();
        let mut world = World { hub, size: 16, system: 1.0 };
        world.check();
        for op in ops {
            world.step(op);
            world.check();
        }
    }
}
