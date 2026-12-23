//! The layout as a state machine: layouts tried, kept and gone back from,
//! the preference written elsewhere, the user's shell file written, broken
//! and removed, a save of it refused, windows opened and closed, and the app
//! started again. Every
//! window always shows the layout tried or else the one kept, the built-in
//! one in the place of one that does not load; only keeping one is saved,
//! and the user's file is never touched.

use hal_c2_shell::controller::{self, MAIN};
use hal_c2_shell::controllers::shell_layouts::PREFERENCE;
use hal_c2_shell::json::Json;
use proptest::prelude::*;
use serde_json::json;

use crate::shell_layouts::{File, LOADABLE, Site, UNLOADABLE};

const YOURS: &str = "yours";
const BUILT_IN: &str = "builtin";
const SECOND: &str = "two";
/// One of each kind, and one there is not.
const TRIED: [&str; 6] = [
    YOURS,
    BUILT_IN,
    LOADABLE[0],
    LOADABLE[1],
    UNLOADABLE,
    "cockpit",
];
/// As written elsewhere; one this version does not ship is none.
const PREFERRED: [Option<&str>; 5] = [
    None,
    Some(BUILT_IN),
    Some(LOADABLE[0]),
    Some(UNLOADABLE),
    Some("cockpit"),
];

#[derive(Clone, Debug)]
enum Op {
    Try(&'static str),
    Keep,
    Back,
    /// Its command, which does nothing while there is no way back.
    PressBack,
    Prefer(Option<&'static str>),
    Write(File),
    /// Ljós refused the last save, or a later one applied.
    Refuse(bool),
    OpenWindow,
    CloseWindow,
    Restart,
}

fn file() -> impl Strategy<Value = File> {
    prop_oneof![Just(File::None), Just(File::Good), Just(File::Broken)]
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        6 => proptest::sample::select(&TRIED[..]).prop_map(Op::Try),
        3 => Just(Op::Keep),
        2 => Just(Op::Back),
        1 => Just(Op::PressBack),
        2 => proptest::sample::select(&PREFERRED[..]).prop_map(Op::Prefer),
        3 => file().prop_map(Op::Write),
        2 => any::<bool>().prop_map(Op::Refuse),
        1 => Just(Op::OpenWindow),
        1 => Just(Op::CloseWindow),
        1 => Just(Op::Restart),
    ]
}

#[derive(Debug)]
struct Model {
    file: File,
    kept: &'static str,
    trying: Option<&'static str>,
    failure: Option<&'static str>,
    refused: bool,
    second: bool,
}

impl Model {
    fn read(preference: Option<&'static str>) -> &'static str {
        preference.filter(|id| *id != "cockpit").unwrap_or(YOURS)
    }

    fn current(&self) -> &'static str {
        self.trying.unwrap_or(self.kept)
    }

    /// Without a file of their own, the user's layout is the built-in one.
    fn listed(&self, id: &'static str) -> &'static str {
        if id == YOURS && self.file == File::None {
            BUILT_IN
        } else {
            id
        }
    }

    fn fails(&self, id: &str) -> bool {
        id == UNLOADABLE || (id == YOURS && self.file == File::Broken)
    }

    fn try_layout(&mut self, id: &'static str) {
        if id == "cockpit" || (id == YOURS && self.file == File::None) {
            return;
        }
        if id == self.listed(self.kept) {
            return self.back();
        }
        let id = if id == BUILT_IN && self.file == File::None {
            YOURS
        } else {
            id
        };
        if self.trying == Some(id) {
            return;
        }
        if id == YOURS && self.refused && self.file != File::None {
            self.trying = None;
            self.failure = Some(YOURS);
            return;
        }
        self.trying = Some(id);
        self.failure = None;
    }

    fn back(&mut self) {
        self.trying = None;
        self.failure = None;
    }

    /// What does not load gives way: a layout tried to the one kept.
    fn settle(&mut self) {
        if self.trying.is_some() && self.fails(self.current()) {
            self.failure = self.trying.take();
        }
        let current = self.current();
        if !self.fails(current) {
            if self.failure == Some(current) {
                self.failure = None;
            }
        } else if current != YOURS {
            self.failure = Some(current);
        }
    }

    fn shown(&self) -> &'static str {
        match self.current() {
            id if self.fails(id) => "built-in",
            YOURS if self.file == File::Good => "mine",
            YOURS | BUILT_IN => "built-in",
            id => id,
        }
    }
}

#[test]
fn every_window_shows_the_layout_tried_or_kept_in_any_order() {
    let site = Site::new();
    proptest!(ProptestConfig::with_cases(48), |(
        first in file(),
        kept in proptest::sample::select(&PREFERRED[..]),
        ops in prop::collection::vec(op(), 1..40),
    )| {
        site.reset(first, kept);
        let mut m = Model {
            file: first,
            kept: Model::read(kept),
            trying: None,
            failure: None,
            refused: false,
            second: false,
        };
        let mut saved = json!(kept);
        let mut desk = site.start(first);
        m.settle();
        for op in ops {
            match op {
                Op::Try(id) => {
                    desk.try_layout(id);
                    m.try_layout(id);
                }
                Op::Keep => {
                    desk.act("shellLayout.keep", json!({}));
                    if let Some(id) = m.trying.take() {
                        m.kept = id;
                        saved = if id == YOURS { Json::Null } else { json!(id) };
                    }
                }
                Op::Back => {
                    desk.act("shellLayout.back", json!({}));
                    m.back();
                }
                Op::PressBack => {
                    desk.press_back();
                    if m.trying.is_some() {
                        m.back();
                    }
                }
                Op::Prefer(id) => {
                    desk.prefer(id);
                    saved = json!(id);
                    let kept = Model::read(id);
                    if kept != m.kept {
                        m.kept = kept;
                        m.failure = None;
                        if m.trying == Some(kept) {
                            m.trying = None;
                        }
                    }
                }
                Op::Write(file) => {
                    desk.write(file);
                    m.file = file;
                }
                Op::Refuse(refused) => {
                    desk.refuse(refused);
                    m.refused = refused;
                }
                Op::OpenWindow => {
                    controller::open_window(&desk.hub.engine, Some(SECOND));
                    desk.hub.advance(1);
                    m.second = true;
                }
                Op::CloseWindow => {
                    if m.second {
                        controller::close_window(&desk.hub.engine, SECOND);
                        desk.hub.advance(1);
                        m.second = false;
                    }
                }
                Op::Restart => {
                    drop(desk);
                    desk = site.start(m.file);
                    m.back();
                    m.refused = false;
                    m.second = false;
                }
            }
            m.settle();

            prop_assert_eq!(desk.shown_in(MAIN), m.shown(), "{:?}", m);
            if m.second {
                prop_assert_eq!(desk.shown_in(SECOND), m.shown(), "{:?}", m);
            }
            let state = desk.state();
            prop_assert_eq!(desk.having("current"), [m.listed(m.current())], "{:?}", m);
            prop_assert_eq!(desk.having("kept"), [m.listed(m.kept)], "{:?}", m);
            let trying = m.trying.map_or("", |id| m.listed(id));
            prop_assert_eq!(&state["trying"], trying, "{:?}", m);
            prop_assert_eq!(state["error"]["id"].as_str(), m.failure, "{:?}", m);
            let has_own = state["layouts"][0]["id"] == YOURS;
            prop_assert_eq!(has_own, m.file != File::None, "{:?}", m);
            // Only what was kept is saved.
            prop_assert_eq!(&site.preferences()[PREFERENCE], &saved, "{:?}", m);
            // A layout is never put in the place of the user's file.
            let text = std::fs::read_to_string(site.shell_file()).ok();
            prop_assert_eq!(text, m.file.text(), "{:?}", m);
        }
    });
}
