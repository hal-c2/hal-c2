//! The keymap. Laws of the pure functions (`keybindings.rs`): a key's text
//! and its parse, a condition's text and its parse, the window shortcut a
//! key registers and a recorded key. Then the `Keymap` as a state machine
//! against a fake MC that keeps keybindings.json as the real one does
//! (apps/server-ex lib/hal_c2/keybindings.ex): rules pushed, saved, removed
//! and reset from a row, the MC's answers held back, refused or arriving
//! late, the platform, the model picker and the palette switching. After
//! every step the rows, the registered shortcuts and the command every key
//! runs in every focus are the model's, and each change signal fired for a
//! change. (Ported from mobile-qt's `tst_KeysKeybindingsProp`.)

use std::cell::RefCell;
use std::collections::BTreeMap;
use std::rc::Rc;

use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::commands::Commands;
use hal_c2_shell::controllers::keybindings::{
    APPEARANCE_CYCLE, Focus, KeybindingsObject, Keymap, OVER_PALETTE,
};
use hal_c2_shell::json::{self, Json};
use hal_c2_shell::keybindings::{
    self as kb, Binding, Rule, Shortcut, When, default_bindings_for, evaluate, is_command,
    key_text, parse_shortcut, parse_when, qt, recorded_key, sequence, when_text,
};
use hal_c2_shell::mc::McError;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;

const UPSERT: &str = "hal-c2.upsertKeybinding";
const REMOVE: &str = "hal-c2.removeKeybinding";

// --- the laws ---

const KEYS: [&str; 27] = [
    "a",
    "k",
    "0",
    "9",
    "[",
    "]",
    "=",
    "+",
    "-",
    ",",
    "/",
    ";",
    "'",
    "`",
    "\\",
    " ",
    "escape",
    "enter",
    "arrowup",
    "arrowleft",
    "f5",
    "f12",
    "tab",
    "backspace",
    "delete",
    "home",
    "pageup",
];

fn shortcut() -> impl Strategy<Value = Shortcut> {
    (
        proptest::sample::select(&KEYS[..]),
        any::<bool>(),
        any::<bool>(),
        any::<bool>(),
        any::<bool>(),
        any::<bool>(),
    )
        .prop_map(|(key, meta, ctrl, shift, alt, mod_)| Shortcut {
            key: key.to_owned(),
            meta,
            ctrl,
            shift,
            alt,
            mod_,
        })
}

/// Draws from a vector of random numbers the strategy supplied.
struct Dice(Vec<u32>, usize);

impl Dice {
    fn below(&mut self, n: usize) -> usize {
        let value = self.0[self.1 % self.0.len()] as usize;
        self.1 += 1;
        value % n
    }

    fn flip(&mut self) -> bool {
        self.below(2) == 1
    }
}

/// A way a user may spell it in keybindings.json: modifiers in any order and
/// under any of their names, any case, spaces around the parts.
fn spelling(shortcut: &Shortcut, dice: &mut Dice) -> String {
    let cased = |token: &str, dice: &mut Dice| {
        if dice.flip() {
            token.to_uppercase()
        } else {
            token.to_owned()
        }
    };
    let padded = |token: String, dice: &mut Dice| {
        if dice.flip() {
            format!(" {token} ")
        } else {
            token
        }
    };
    let mut modifiers: Vec<&str> = Vec::new();
    if shortcut.meta {
        modifiers.push(["cmd", "meta"][dice.below(2)]);
    }
    if shortcut.ctrl {
        modifiers.push(["ctrl", "control"][dice.below(2)]);
    }
    if shortcut.alt {
        modifiers.push(["alt", "option"][dice.below(2)]);
    }
    if shortcut.shift {
        modifiers.push("shift");
    }
    if shortcut.mod_ {
        modifiers.push("mod");
    }
    let mut tokens: Vec<String> = Vec::new();
    for modifier in modifiers {
        let at = dice.below(tokens.len() + 1);
        let token = cased(modifier, dice);
        tokens.insert(at, padded(token, dice));
    }
    let key = match shortcut.key.as_str() {
        " " => "space",
        "escape" => ["esc", "escape"][dice.below(2)],
        other => other,
    };
    // "+" as the key is only read last ("mod++").
    let at = if key == "+" {
        tokens.len()
    } else {
        dice.below(tokens.len() + 1)
    };
    let token = cased(key, dice);
    tokens.insert(at, padded(token, dice));
    tokens.join("+")
}

/// The modifiers a shortcut holds once `mod` is the platform's.
fn pressed(shortcut: &Shortcut, mac: bool) -> (String, bool, bool, bool, bool) {
    (
        shortcut.key.clone(),
        shortcut.meta || (shortcut.mod_ && mac),
        shortcut.ctrl || (shortcut.mod_ && !mac),
        shortcut.shift,
        shortcut.alt,
    )
}

fn when_tree() -> impl Strategy<Value = When> {
    let leaf = proptest::sample::select(&["a", "b", "c", "true", "false"][..])
        .prop_map(|name| When::Identifier(name.to_owned()));
    leaf.prop_recursive(4, 32, 2, |inner| {
        prop_oneof![
            inner.clone().prop_map(|w| When::Not(Box::new(w))),
            (inner.clone(), inner.clone()).prop_map(|(l, r)| When::And(Box::new(l), Box::new(r))),
            (inner.clone(), inner).prop_map(|(l, r)| When::Or(Box::new(l), Box::new(r))),
        ]
    })
}

fn same_meaning(left: &When, right: &When) -> bool {
    (0..8).all(|bits| {
        let context: kb::Context = [("a", 1), ("b", 2), ("c", 4)]
            .into_iter()
            .map(|(name, bit)| (name.to_owned(), bits & bit != 0))
            .collect();
        evaluate(Some(left), &context) == evaluate(Some(right), &context)
    })
}

/// The portable key name a Qt key sequence shows, as its own table has it.
fn qt_name(key: &str) -> String {
    match key {
        " " => "Space".into(),
        "arrowup" => "Up".into(),
        "arrowleft" => "Left".into(),
        "escape" => "Esc".into(),
        "enter" => "Return".into(),
        "tab" => "Tab".into(),
        "backspace" => "Backspace".into(),
        "delete" => "Del".into(),
        "home" => "Home".into(),
        "pageup" => "PgUp".into(),
        other => other.to_uppercase(),
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 256, ..ProptestConfig::default() })]

    #[test]
    fn a_keys_text_parses_back_to_the_key(shortcut in shortcut()) {
        prop_assert_eq!(parse_shortcut(&key_text(&shortcut)), Some(shortcut));
    }

    #[test]
    fn every_spelling_of_a_key_parses_to_it_and_prints_the_one_way(
        shortcut in shortcut(),
        dice in proptest::collection::vec(any::<u32>(), 32),
    ) {
        let text = spelling(&shortcut, &mut Dice(dice, 0));
        let parsed = parse_shortcut(&text);
        prop_assert_eq!(parsed.as_ref(), Some(&shortcut), "{}", text);
        let again = parse_shortcut(&key_text(parsed.as_ref().unwrap())).unwrap();
        prop_assert_eq!(key_text(&again), key_text(&shortcut));
    }

    #[test]
    fn a_conditions_text_parses_back_to_the_same_condition(when in when_tree()) {
        let text = when_text(Some(&when));
        let parsed = parse_when(&text);
        prop_assert!(parsed.is_some(), "{}", text);
        let parsed = parsed.unwrap();
        prop_assert!(same_meaning(&parsed, &when), "{}", text);
        prop_assert_eq!(when_text(Some(&parsed)), text);
    }

    #[test]
    fn a_shortcut_registers_one_key_which_no_other_shortcut_shares(
        mac in any::<bool>(),
        first in shortcut(),
        second in shortcut(),
    ) {
        let text = sequence(&first, mac);
        // Every key drawn has a Qt name, so a key registers exactly when it
        // holds a modifier other than Shift; the rest belong to the control.
        let (key, meta, ctrl, shift, alt) = pressed(&first, mac);
        if !(meta || ctrl || alt) {
            prop_assert_eq!(&text, "");
        } else {
            // Qt's portable Ctrl is Command on macOS, and its Meta is
            // Control; the names come in Qt's order.
            let mut expected = String::new();
            if if mac { meta } else { ctrl } {
                expected += "Ctrl+";
            }
            if if mac { ctrl } else { meta } {
                expected += "Meta+";
            }
            if alt {
                expected += "Alt+";
            }
            if shift {
                expected += "Shift+";
            }
            expected += &qt_name(&key);
            prop_assert_eq!(&text, &expected);
        }
        if !text.is_empty() && text == sequence(&second, mac) {
            prop_assert_eq!(pressed(&first, mac), pressed(&second, mac));
        }
    }

    #[test]
    fn a_recorded_key_is_canonical_and_its_shortcut_is_the_key_pressed(
        mac in any::<bool>(),
        key in proptest::sample::select(&[
            (0x41, "A"), (0x4b, "K"), (0x5a, "Z"), (0x30, "0"), (0x37, "7"), (0x5b, "["),
            (0x2c, ","), (0x2d, "-"), (0x3d, "="), (0x2f, "/"), (qt::KEY_SPACE, "Space"),
            (qt::KEY_UP, "Up"), (qt::KEY_RETURN, "Return"), (qt::KEY_TAB, "Tab"),
            (qt::KEY_F1 + 4, "F5"), (qt::KEY_DELETE, "Del"), (qt::KEY_HOME, "Home"),
            (qt::KEY_PAGE_UP, "PgUp"), (qt::KEY_BACKSPACE, "Backspace"),
        ][..]),
        held in proptest::collection::vec(any::<bool>(), 4),
    ) {
        let (code, name) = key;
        let mut modifiers = 0;
        for (on, flag) in held.iter().zip([qt::CONTROL, qt::ALT, qt::SHIFT, qt::META]) {
            if *on {
                modifiers |= flag;
            }
        }
        // Shift turns a digit or a symbol into another key, which Qt reports.
        let printable = code > qt::KEY_SPACE && code <= qt::KEY_ASCII_TILDE;
        let letter = (0x41..=0x5a).contains(&code);
        prop_assume!(modifiers & qt::SHIFT == 0 || !printable || letter);
        let recorded = recorded_key(code, modifiers, mac);
        // Every key drawn is one a keymap can record; with no modifier held
        // it is typing, not a chord, and nothing is recorded.
        if modifiers == 0 {
            prop_assert_eq!(recorded, "");
            return Ok(());
        }
        prop_assert!(!recorded.is_empty(), "{:#x} {:#x} dropped", code, modifiers);
        let parsed = parse_shortcut(&recorded);
        prop_assert!(parsed.is_some(), "{}", recorded);
        let parsed = parsed.unwrap();
        prop_assert_eq!(key_text(&parsed), recorded);
        let text = sequence(&parsed, mac);
        if modifiers & (qt::CONTROL | qt::ALT | qt::META) != 0 {
            let mut expected = String::new();
            if modifiers & qt::CONTROL != 0 {
                expected += "Ctrl+";
            }
            if modifiers & qt::META != 0 {
                expected += "Meta+";
            }
            if modifiers & qt::ALT != 0 {
                expected += "Alt+";
            }
            if modifiers & qt::SHIFT != 0 {
                expected += "Shift+";
            }
            expected += name;
            prop_assert_eq!(text, expected);
        } else {
            prop_assert_eq!(text, "");
        }
    }
}

// --- the controller ---

const COMMANDS: [&str; 8] = [
    "diff.toggle",
    "chat.new",
    "thread.pin",
    "terminal.toggle",
    "navigation.back",
    "script.test.run",
    "composer.increaseEffort",
    "bogus.command",
];
/// The same keys spelled several ways, and one that does not parse.
const RULE_KEYS: [&str; 10] = [
    "mod+k",
    "Mod+K",
    " mod+k ",
    "mod+shift+y",
    "shift+mod+y",
    "ctrl+alt+x",
    "control+alt+x",
    "mod+j",
    "mod+d",
    "mod+k+j",
];
const RULE_WHENS: [&str; 9] = [
    "",
    "terminalFocus",
    "!terminalFocus",
    "composerFocus && turnRunning",
    "composerFocus&&turnRunning",
    "modelPickerOpen",
    "filesFocus",
    "!filesFocus && editableFocus",
    "(",
];
const MENU_KEYS: [(&str, &str); 5] = [
    ("mod+,", "settings.open"),
    ("mod+0", "view.resetZoom"),
    ("mod+=", "view.zoomIn"),
    ("mod++", "view.zoomIn"),
    ("mod+-", "view.zoomOut"),
];
/// As the window names them ([`FOCUSES`]).
const PLACES: [&str; 7] = [
    "chrome",
    "composer",
    "editable",
    "terminal",
    "preview",
    "files",
    "filesEditable",
];
const FOCUSES: [Focus; 7] = [
    Focus {
        terminal: false,
        composer: false,
        editable: false,
        preview: false,
        files: false,
    },
    Focus {
        terminal: false,
        composer: true,
        editable: true,
        preview: false,
        files: false,
    },
    Focus {
        terminal: false,
        composer: false,
        editable: true,
        preview: false,
        files: false,
    },
    Focus {
        terminal: true,
        composer: false,
        editable: false,
        preview: false,
        files: false,
    },
    Focus {
        terminal: false,
        composer: false,
        editable: false,
        preview: true,
        files: false,
    },
    Focus {
        terminal: false,
        composer: false,
        editable: false,
        preview: false,
        files: true,
    },
    Focus {
        terminal: false,
        composer: false,
        editable: true,
        preview: false,
        files: true,
    },
];
const CYCLING: [&str; 3] = [
    APPEARANCE_CYCLE,
    "composer.increaseEffort",
    "composer.decreaseEffort",
];

fn some_rule() -> impl Strategy<Value = Json> {
    (0..COMMANDS.len(), 0..RULE_KEYS.len(), 0..RULE_WHENS.len()).prop_map(|(command, key, when)| {
        let mut rule = json!({"key": RULE_KEYS[key], "command": COMMANDS[command]});
        if !RULE_WHENS[when].is_empty() {
            rule["when"] = json!(RULE_WHENS[when]);
        }
        rule
    })
}

/// A binding in force, and the user's rule it came from (none for a default).
#[derive(Clone, Debug)]
struct Bound {
    binding: Binding,
    rule: Option<Json>,
}

impl Bound {
    fn key(&self) -> String {
        key_text(&self.binding.shortcut)
    }

    fn when(&self) -> String {
        when_text(self.binding.when.as_ref())
    }

    /// The rule the MC stores for a row: the user's own, else the default's
    /// text.
    fn stored(&self) -> Json {
        if let Some(rule) = &self.rule {
            return rule.clone();
        }
        let mut rule = json!({"command": self.binding.command, "key": self.key()});
        if !self.when().is_empty() {
            rule["when"] = json!(self.when());
        }
        rule
    }
}

/// The merge: the user's rules that parse and name a command, over the
/// defaults of every command they do not bind.
fn effective(rules: &[Json], mac: bool) -> Vec<Bound> {
    let custom: Vec<Bound> = rules
        .iter()
        .filter_map(|value| {
            let rule = Rule::from_json(value)?;
            if !is_command(&rule.command) {
                return None;
            }
            Some(Bound {
                binding: kb::compile(&rule)?,
                rule: Some(value.clone()),
            })
        })
        .collect();
    let mut bound: Vec<Bound> = default_bindings_for(mac)
        .iter()
        .filter(|binding| {
            !custom
                .iter()
                .any(|mine| mine.binding.command == binding.command)
        })
        .map(|binding| Bound {
            binding: binding.clone(),
            rule: None,
        })
        .collect();
    bound.extend(custom);
    bound
}

#[derive(Clone, Debug)]
struct Call {
    method: &'static str,
    payload: Json,
    refused: bool,
}

/// keybindings.ex's upsert and remove.
fn applied(rules: &[Json], call: &Call) -> Vec<Json> {
    if call.refused {
        return rules.to_vec();
    }
    let mut rule = call.payload.clone();
    let replace = rule.as_object_mut().and_then(|o| o.remove("replace"));
    let mut next: Vec<Json> = rules
        .iter()
        .filter(|value| {
            **value != rule
                && (call.method == REMOVE || replace.as_ref().is_none_or(|r| *value != r))
        })
        .cloned()
        .collect();
    if call.method == UPSERT {
        next.push(rule);
    }
    while next.len() > 256 {
        next.remove(0);
    }
    next
}

#[derive(Clone, Default)]
struct Model {
    /// What the MC's keybindings.json holds, and the client was last pushed.
    rules: Vec<Json>,
    /// Calls the MC has not answered yet, oldest first.
    pending: Vec<Call>,
    holding: bool,
    mac: bool,
    picker: bool,
    palette: bool,
}

impl Model {
    fn bound(&self) -> Vec<Bound> {
        effective(&self.rules, self.mac)
    }

    fn call(&mut self, call: Call) {
        if self.holding {
            self.pending.push(call);
        } else {
            self.rules = applied(&self.rules, &call);
        }
    }

    fn context(&self, focus: Focus) -> kb::Context {
        [
            ("modelPickerOpen", self.picker),
            ("terminalFocus", focus.terminal),
            ("composerFocus", focus.composer),
            ("editableFocus", focus.editable),
            ("previewFocus", focus.preview),
            ("filesFocus", focus.files),
            ("isDesktop", true),
        ]
        .into_iter()
        .map(|(name, on)| (name.to_owned(), on))
        .collect()
    }

    fn menu(&self) -> Vec<(String, &'static str)> {
        MENU_KEYS
            .iter()
            .map(|(key, command)| {
                (
                    sequence(&parse_shortcut(key).expect("menu keys parse"), self.mac),
                    *command,
                )
            })
            .collect()
    }

    /// The newest binding on `text` whose condition holds, then the menu's;
    /// an open palette keeps every key but its own and the window's.
    fn resolved(&self, bound: &[Bound], text: &str, focus: Focus) -> String {
        let command = self.pressed(bound, text, focus);
        if self.palette && !OVER_PALETTE.contains(&command.as_str()) {
            return String::new();
        }
        command
    }

    fn pressed(&self, bound: &[Bound], text: &str, focus: Focus) -> String {
        let now = self.context(focus);
        for entry in bound.iter().rev() {
            if sequence(&entry.binding.shortcut, self.mac) == text
                && evaluate(entry.binding.when.as_ref(), &now)
            {
                return entry.binding.command.clone();
            }
        }
        self.menu()
            .into_iter()
            .find(|(sequence, _)| sequence == text)
            .map(|(_, command)| command.to_owned())
            .unwrap_or_default()
    }

    /// Every sequence bound, once, in the order first bound.
    fn all(&self, bound: &[Bound]) -> Vec<String> {
        let mut list: Vec<String> = Vec::new();
        let texts = bound
            .iter()
            .map(|entry| sequence(&entry.binding.shortcut, self.mac))
            .chain(self.menu().into_iter().map(|(sequence, _)| sequence));
        for text in texts {
            if !text.is_empty() && !list.contains(&text) {
                list.push(text);
            }
        }
        list
    }
}

#[derive(Clone, Debug)]
enum Op {
    /// The MC's file changes under the client (edited by hand, or by another
    /// one).
    Push(Vec<Json>),
    /// Settings → Keybindings: a new binding, or a row's key and condition
    /// edited.
    Save {
        command: usize,
        key: usize,
        when: usize,
        replacing: Option<(bool, usize)>,
        refused: bool,
    },
    /// A row's remove or reset button.
    Row {
        target: (bool, usize),
        reset: bool,
        refused: bool,
    },
    /// The MC goes slow: calls wait for Answer.
    Hold,
    Answer,
    SetMac(bool),
    SetPicker(bool),
    SetPalette(bool),
}

fn target() -> impl Strategy<Value = (bool, usize)> {
    // The user's rows mostly, which are the ones edited.
    (
        prop_oneof![3 => Just(true), 1 => Just(false)],
        any::<usize>(),
    )
}

fn refused() -> impl Strategy<Value = bool> {
    prop_oneof![5 => Just(false), 1 => Just(true)]
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        1 => proptest::collection::vec(some_rule(), 0..4).prop_map(Op::Push),
        2 => (
            0..COMMANDS.len(),
            0..RULE_KEYS.len(),
            0..RULE_WHENS.len(),
            proptest::option::of(target()),
            refused(),
        )
            .prop_map(|(command, key, when, replacing, refused)| Op::Save {
                command,
                key,
                when,
                replacing,
                refused,
            }),
        2 => (target(), any::<bool>(), refused())
            .prop_map(|(target, reset, refused)| Op::Row { target, reset, refused }),
        1 => Just(Op::Hold),
        1 => Just(Op::Answer),
        1 => any::<bool>().prop_map(Op::SetMac),
        1 => any::<bool>().prop_map(Op::SetPicker),
        1 => any::<bool>().prop_map(Op::SetPalette),
    ]
}

/// What a change signal last showed, and the ones that fired for nothing.
#[derive(Default)]
struct Signals {
    bindings: Json,
    custom: Json,
    shortcuts: Json,
    saving: Json,
    /// How many rules there were when bindings last notified: a rule
    /// that changes no row still counts, and repaints.
    counted: Json,
    idle: Vec<&'static str>,
}

struct World {
    hub: Hub,
    keymap: Keymap,
    object: ljos::prelude::ObjectId,
    /// What the fake MC's keybindings.json holds.
    rules: Vec<Json>,
    /// Whether each call that reached the MC is refused, by its place among
    /// the calls.
    refusals: BTreeMap<usize, bool>,
    known: usize,
    holding: bool,
    signals: Rc<RefCell<Signals>>,
}

impl World {
    fn new() -> World {
        let hub = Hub::new();
        let keymap = Keymap::of(&hub.engine);
        keymap.set_mac(&hub.engine, false);
        hub.mc.set_ready(&hub.engine, true);
        // What the first rules published (a batch delivers its notifies
        // later) reaches nobody who connects after it.
        hub.advance(1);
        let object = Bridge::main(&hub.engine)
            .singleton::<KeybindingsObject>(&hub.engine)
            .unwrap();
        let signals = Rc::new(RefCell::new(Signals::default()));
        let world = World {
            hub,
            keymap,
            object,
            rules: Vec::new(),
            refusals: BTreeMap::new(),
            known: 0,
            holding: false,
            signals,
        };
        {
            let mut seen = world.signals.borrow_mut();
            seen.bindings = world.read("bindings");
            seen.custom = world.read("customCount");
            seen.shortcuts = world.read("shortcuts");
            seen.saving = world.read("saving");
            seen.counted = seen.custom.clone();
        }
        for (signal, property) in [
            ("bindingsChanged", "bindings"),
            ("customCountChanged", "customCount"),
            ("shortcutsChanged", "shortcuts"),
            ("savingChanged", "saving"),
        ] {
            let seen = world.signals.clone();
            world
                .hub
                .engine
                .connect_by_name(object, signal, move |engine, _| {
                    let now = json::from_value(engine, &engine.read_by_name(object, property));
                    let mut seen = seen.borrow_mut();
                    let before = match property {
                        "bindings" => &mut seen.bindings,
                        "customCount" => &mut seen.custom,
                        "shortcuts" => &mut seen.shortcuts,
                        _ => &mut seen.saving,
                    };
                    let mut idle = *before == now;
                    *before = now;
                    if property == "bindings" {
                        let count =
                            json::from_value(engine, &engine.read_by_name(object, "customCount"));
                        idle &= seen.counted == count;
                        seen.counted = count;
                    }
                    if idle {
                        seen.idle.push(signal);
                    }
                })
                .unwrap();
        }
        world
    }

    fn read(&self, property: &str) -> Json {
        json::from_value(
            &self.hub.engine,
            &self.hub.engine.read_by_name(self.object, property),
        )
    }

    /// The MC reloaded keybindings.json.
    fn push(&self) {
        self.hub.mc.frame(
            &self.hub.engine,
            "config",
            "env-1",
            json!({"t": "config.keybindings", "rules": self.rules}),
        );
    }

    /// Notes each call that reached the MC since, with whether it is refused.
    fn arrive(&mut self, refused: Option<bool>) {
        let calls = self.hub.mc.calls.borrow().len();
        for index in self.known..calls {
            self.refusals.insert(index, refused.unwrap_or(false));
        }
        self.known = calls;
    }

    /// Answers every call waiting, oldest first, as the MC does.
    fn answer_held(&mut self) {
        let calls: Vec<(usize, String, Json)> = self
            .hub
            .mc
            .calls
            .borrow()
            .iter()
            .enumerate()
            .map(|(index, (_, method, payload))| (index, method.clone(), payload.clone()))
            .collect();
        for (index, method, payload) in calls {
            if !self.hub.mc.is_pending(index) || (method != UPSERT && method != REMOVE) {
                continue;
            }
            let refused = self.refusals.get(&index).copied().unwrap_or(false);
            if refused {
                self.hub.mc.reply(
                    &self.hub.engine,
                    index,
                    Err(McError {
                        message: "Read-only file system".into(),
                        detail: Json::Null,
                    }),
                );
                continue;
            }
            let call = Call {
                method: if method == UPSERT { UPSERT } else { REMOVE },
                payload,
                refused: false,
            };
            self.rules = applied(&self.rules, &call);
            self.hub
                .mc
                .reply(&self.hub.engine, index, Ok(json!({"rules": self.rules})));
            self.push();
        }
    }

    /// The row of `bound` among the controller's.
    fn row(&self, bound: &Bound) -> Option<Json> {
        self.keymap.rows().into_iter().find(|row| {
            row["command"] == bound.binding.command.as_str()
                && row["key"] == bound.key().as_str()
                && row["when"] == bound.when().as_str()
                // Two rules may read alike; the row says which it stands for.
                && bound.rule.as_ref().is_none_or(|rule| row["rule"] == *rule)
        })
    }

    fn check(&self, model: &Model) {
        let bound = model.bound();
        assert_eq!(self.keymap.saving(), !model.pending.is_empty(), "saving");
        assert_eq!(self.keymap.custom_count(), model.rules.len(), "custom");

        let mut expected: Vec<String> = bound
            .iter()
            .map(|entry| format!("{}|{}|{}", entry.binding.command, entry.key(), entry.when()))
            .collect();
        let mut rows: Vec<String> = self
            .keymap
            .rows()
            .iter()
            .map(|row| {
                let text = |key: &str| row[key].as_str().unwrap_or_default().to_owned();
                format!("{}|{}|{}", text("command"), text("key"), text("when"))
            })
            .collect();
        expected.sort();
        rows.sort();
        assert_eq!(rows, expected, "rows");

        let commands = Commands::of(&self.hub.engine);
        let native = |command: &str| {
            commands.contains(&self.hub.engine, command)
                || (command.starts_with("script.") && command.ends_with(".run"))
        };
        // Held down, a key that steps through states (the appearance, the
        // effort) in any place must not spin through them.
        let cycles = |text: &str| {
            FOCUSES
                .iter()
                .any(|focus| CYCLING.contains(&model.resolved(&bound, text, *focus).as_str()))
        };
        let all = model.all(&bound);
        let shortcuts: Vec<Json> = all
            .iter()
            .map(|text| {
                let mut row = json!({"sequence": text, "autoRepeat": !cycles(text)});
                for (place, focus) in PLACES.iter().zip(FOCUSES) {
                    row[*place] = json!(native(&model.resolved(&bound, text, focus)));
                }
                row
            })
            .collect();
        assert_eq!(self.keymap.shortcuts(), shortcuts, "shortcuts");
        for text in all.iter().map(String::as_str).chain(["Ctrl+Q", "Meta+K"]) {
            for focus in FOCUSES {
                assert_eq!(
                    self.keymap.resolve(&self.hub.engine, text, focus),
                    model.resolved(&bound, text, focus),
                    "{text} at {focus:?}"
                );
            }
        }

        // Every signal fired for a change, and every change fired its signal.
        let seen = self.signals.borrow();
        assert!(seen.idle.is_empty(), "fired for nothing: {:?}", seen.idle);
        assert_eq!(seen.bindings, self.read("bindings"));
        assert_eq!(seen.bindings, Json::Array(self.keymap.rows()));
        assert_eq!(seen.custom, json!(self.keymap.custom_count()));
        assert_eq!(seen.shortcuts, Json::Array(self.keymap.shortcuts()));
        assert_eq!(seen.saving, json!(self.keymap.saving()));
    }

    /// A binding in force, by its place among the model's.
    fn some_bound(model: &Model, mine: bool, at: usize) -> Bound {
        let bound = model.bound();
        let users: Vec<Bound> = bound
            .iter()
            .filter(|entry| entry.rule.is_some())
            .cloned()
            .collect();
        let pool = if mine && !users.is_empty() {
            users
        } else {
            bound
        };
        pool[at % pool.len()].clone()
    }

    fn step(&mut self, model: &mut Model, op: Op) {
        match op {
            Op::Push(rules) => {
                model.rules = rules.clone();
                self.rules = rules;
                self.push();
            }
            Op::Save {
                command,
                key,
                when,
                replacing,
                refused,
            } => {
                let replacing = replacing.map(|(mine, at)| World::some_bound(model, mine, at));
                let row = replacing.as_ref().map(|bound| {
                    self.row(bound)
                        .unwrap_or_else(|| panic!("no row for {bound:?}"))
                });
                let mut payload =
                    json!({"command": COMMANDS[command], "key": RULE_KEYS[key].trim()});
                if !RULE_WHENS[when].trim().is_empty() {
                    payload["when"] = json!(RULE_WHENS[when].trim());
                }
                if let Some(bound) = &replacing {
                    payload["replace"] = bound.stored();
                }
                model.call(Call {
                    method: UPSERT,
                    payload,
                    refused,
                });
                self.keymap.save(
                    &self.hub.engine,
                    COMMANDS[command],
                    RULE_KEYS[key],
                    RULE_WHENS[when],
                    row.as_ref(),
                );
                self.arrive(Some(refused));
            }
            Op::Row {
                target: (mine, at),
                reset,
                refused,
            } => {
                let target = World::some_bound(model, mine, at);
                let row = self
                    .row(&target)
                    .unwrap_or_else(|| panic!("no row for {target:?}"));
                // What the row asks of the MC, if anything: a reset puts back
                // the command's default with the same condition, else its
                // first.
                let call = if reset {
                    let mut standard = None;
                    let mut same_when = None;
                    let mut fallback = None;
                    for entry in default_bindings_for(model.mac) {
                        if entry.command != target.binding.command {
                            continue;
                        }
                        fallback.get_or_insert(entry);
                        if when_text(entry.when.as_ref()) != target.when() {
                            continue;
                        }
                        same_when.get_or_insert(entry);
                        if key_text(&entry.shortcut) == target.key() {
                            standard = Some(entry);
                            break;
                        }
                    }
                    standard.or(same_when).or(fallback).map(|standard| {
                        let mut payload = json!({
                            "command": target.binding.command,
                            "key": key_text(&standard.shortcut),
                            "replace": target.stored(),
                        });
                        if standard.when.is_some() {
                            payload["when"] = json!(when_text(standard.when.as_ref()));
                        }
                        Call {
                            method: UPSERT,
                            payload,
                            refused,
                        }
                    })
                } else {
                    Some(Call {
                        method: REMOVE,
                        payload: target.stored(),
                        refused,
                    })
                };
                if let Some(call) = call {
                    model.call(call);
                }
                if reset {
                    self.keymap.reset(&self.hub.engine, &row);
                } else {
                    self.keymap.remove(&self.hub.engine, &row);
                }
                self.arrive(Some(refused));
            }
            Op::Hold => {
                model.holding = true;
                self.holding = true;
            }
            Op::Answer => {
                for call in std::mem::take(&mut model.pending) {
                    model.rules = applied(&model.rules, &call);
                }
                model.holding = false;
                self.holding = false;
                self.answer_held();
            }
            Op::SetMac(mac) => {
                model.mac = mac;
                self.keymap.set_mac(&self.hub.engine, mac);
            }
            Op::SetPicker(open) => {
                model.picker = open;
                self.keymap.set_model_picker_open(&self.hub.engine, open);
            }
            Op::SetPalette(open) => {
                model.palette = open;
                self.keymap.set_palette_open(&self.hub.engine, open);
            }
        }
        if !self.holding {
            self.answer_held();
        }
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 64, ..ProptestConfig::default() })]

    #[test]
    fn the_keymaps_rows_shortcuts_and_keys_are_the_models(
        ops in proptest::collection::vec(op(), 1..30),
    ) {
        let mut world = World::new();
        let mut model = Model::default();
        world.check(&model);
        for op in ops {
            world.step(&mut model, op);
            world.check(&model);
        }
        // Nothing is left waiting.
        world.holding = false;
        world.answer_held();
    }
}

// --- the app menu bar ---
//
// The menu bar's commands (`Keymap::menu`) are rebuilt once a controller
// returns, not once per change. After any steps, alone or several in one
// run, what it shows is what building it from scratch shows: every command
// in the registry, its title, whether it is enabled, and in each focus the
// key that runs it there.

/// Commands bound by default, by a menu accelerator, and by neither.
const MENU_COMMANDS: [&str; 8] = [
    "diff.toggle",
    "terminal.split",
    "chat.new",
    "settings.open",
    "view.zoomIn",
    "thread.next",
    "test.menu.one",
    "test.menu.two",
];
/// Keys the defaults and the menu's accelerators use, and one they do not.
const MENU_RULE_KEYS: [&str; 5] = ["mod+d", "mod+,", "mod+=", "mod+n", "mod+shift+y"];
const MENU_RULE_WHENS: [&str; 7] = [
    "",
    "terminalFocus",
    "!terminalFocus",
    "draftThreadRoute",
    "turnRunning",
    "composerDraft",
    "terminalOpen && !editableFocus",
];

#[derive(Clone, Debug)]
enum MenuOp {
    Add(usize, bool),
    Remove(usize),
    Enable(usize, bool),
    Retitle(usize, bool),
    Route(bool),
    Turn(bool),
    Composer(bool),
    Push(Vec<Json>),
    Palette(bool),
    Terminal(bool),
    Preview(bool),
    /// Steps one controller run takes.
    Run(Vec<MenuOp>),
}

fn menu_step() -> impl Strategy<Value = MenuOp> {
    let command = 0..MENU_COMMANDS.len();
    let rule = (0..6usize, 0..MENU_RULE_KEYS.len(), 0..MENU_RULE_WHENS.len()).prop_map(
        |(command, key, when)| {
            let mut rule = json!({"key": MENU_RULE_KEYS[key], "command": MENU_COMMANDS[command]});
            if !MENU_RULE_WHENS[when].is_empty() {
                rule["when"] = json!(MENU_RULE_WHENS[when]);
            }
            rule
        },
    );
    prop_oneof![
        3 => (command.clone(), any::<bool>()).prop_map(|(c, t)| MenuOp::Add(c, t)),
        1 => command.clone().prop_map(MenuOp::Remove),
        2 => (command.clone(), any::<bool>()).prop_map(|(c, on)| MenuOp::Enable(c, on)),
        1 => (command, any::<bool>()).prop_map(|(c, t)| MenuOp::Retitle(c, t)),
        1 => any::<bool>().prop_map(MenuOp::Route),
        1 => any::<bool>().prop_map(MenuOp::Turn),
        1 => any::<bool>().prop_map(MenuOp::Composer),
        2 => proptest::collection::vec(rule, 0..4).prop_map(MenuOp::Push),
        1 => any::<bool>().prop_map(MenuOp::Palette),
        1 => any::<bool>().prop_map(MenuOp::Terminal),
        1 => any::<bool>().prop_map(MenuOp::Preview),
    ]
}

fn menu_op() -> impl Strategy<Value = MenuOp> {
    prop_oneof![
        2 => menu_step(),
        1 => proptest::collection::vec(menu_step(), 1..8).prop_map(MenuOp::Run),
    ]
}

/// What the keymap's conditions read.
#[derive(Clone, Default)]
struct MenuModel {
    rules: Vec<Json>,
    draft_route: bool,
    running: bool,
    draft: bool,
    palette: bool,
    terminal: bool,
    preview: bool,
}

impl MenuModel {
    fn context(&self, focus: Focus) -> kb::Context {
        [
            ("previewOpen", self.preview),
            ("previewFocus", focus.preview),
            ("filesFocus", focus.files),
            ("modelPickerOpen", false),
            ("composerDraft", self.draft),
            ("terminalFocus", focus.terminal),
            ("composerFocus", focus.composer),
            ("editableFocus", focus.editable),
            ("terminalOpen", self.terminal),
            ("draftThreadRoute", self.draft_route),
            ("turnRunning", self.running),
            ("isDesktop", true),
            ("isWeb", false),
        ]
        .into_iter()
        .map(|(name, on)| (name.to_owned(), on))
        .collect()
    }

    /// The key that runs `command` in `focus`, built from scratch: the
    /// newest binding for it whose key no newer binding took, else its menu
    /// accelerator on a key no binding took, shown only when pressing it
    /// there runs `command`.
    fn key(&self, bound: &[Bound], command: &str, focus: Focus) -> String {
        let now = self.context(focus);
        let held: Vec<(String, &str)> = bound
            .iter()
            .rev()
            .filter(|entry| evaluate(entry.binding.when.as_ref(), &now))
            .map(|entry| {
                (
                    sequence(&entry.binding.shortcut, false),
                    entry.binding.command.as_str(),
                )
            })
            .collect();
        let menu: Vec<(String, &str)> = MENU_KEYS
            .iter()
            .map(|(key, command)| (sequence(&parse_shortcut(key).unwrap(), false), *command))
            .collect();
        let runs = |text: &str| {
            held.iter()
                .chain(&menu)
                .find(|(sequence, _)| sequence == text)
                .map_or("", |(_, command)| *command)
        };
        let mut claimed: Vec<&str> = Vec::new();
        let mut own = None;
        for (sequence, bound_to) in &held {
            if claimed.contains(&sequence.as_str()) {
                continue;
            }
            claimed.push(sequence.as_str());
            if *bound_to == command {
                own = Some(sequence.clone());
                break;
            }
        }
        let own = own
            .or_else(|| {
                menu.iter()
                    .find(|(sequence, c)| *c == command && !held.iter().any(|(h, _)| h == sequence))
                    .map(|(sequence, _)| sequence.clone())
            })
            .unwrap_or_default();
        if own.is_empty()
            || runs(&own) != command
            || (self.palette && !OVER_PALETTE.contains(&command))
        {
            return String::new();
        }
        own
    }
}

struct MenuWorld {
    hub: Hub,
    keymap: Keymap,
    object: ljos::prelude::ObjectId,
}

impl MenuWorld {
    fn new(model: &MenuModel) -> MenuWorld {
        let hub = Hub::new();
        let keymap = Keymap::of(&hub.engine);
        keymap.set_mac(&hub.engine, false);
        let object = Bridge::main(&hub.engine)
            .singleton::<KeybindingsObject>(&hub.engine)
            .unwrap();
        let world = MenuWorld {
            hub,
            keymap,
            object,
        };
        for step in [
            MenuOp::Route(model.draft_route),
            MenuOp::Turn(model.running),
            MenuOp::Composer(model.draft),
            MenuOp::Palette(model.palette),
            MenuOp::Terminal(model.terminal),
            MenuOp::Preview(model.preview),
        ] {
            world.step(&mut model.clone(), step);
        }
        world
    }

    fn step(&self, model: &mut MenuModel, op: MenuOp) {
        let engine = &self.hub.engine;
        let commands = Commands::of(engine);
        let title = |second: bool| if second { "Second" } else { "First" };
        match op {
            MenuOp::Add(c, t) => commands.add(engine, MENU_COMMANDS[c], title(t), |_| {}),
            MenuOp::Remove(c) => commands.remove(engine, MENU_COMMANDS[c]),
            MenuOp::Enable(c, on) => commands.set_enabled(engine, MENU_COMMANDS[c], on),
            MenuOp::Retitle(c, t) => commands.set_title(engine, MENU_COMMANDS[c], title(t)),
            MenuOp::Route(draft) => {
                model.draft_route = draft;
                let kind = if draft { "draft" } else { "thread" };
                Bridge::of(engine).publish(engine, "route", json!({"kind": kind}));
            }
            MenuOp::Turn(running) => {
                model.running = running;
                Bridge::of(engine).publish(engine, "turn", json!({"running": running}));
            }
            MenuOp::Composer(draft) => {
                model.draft = draft;
                let text = if draft { " hi " } else { "  " };
                Bridge::of(engine).publish(engine, "composer", json!({"text": text}));
            }
            MenuOp::Push(rules) => {
                model.rules = rules.clone();
                self.hub.mc.frame(
                    engine,
                    "config",
                    "env-1",
                    json!({"t": "config.keybindings", "rules": rules}),
                );
            }
            MenuOp::Palette(open) => {
                model.palette = open;
                self.keymap.set_palette_open(engine, open);
            }
            MenuOp::Terminal(open) => {
                model.terminal = open;
                self.keymap.set_terminal_open(engine, open);
            }
            MenuOp::Preview(open) => {
                model.preview = open;
                self.keymap.set_preview_open(engine, open);
            }
            MenuOp::Run(steps) => Bridge::main(engine).hold(engine, || {
                for step in steps {
                    self.step(model, step);
                }
            }),
        }
    }

    fn check(&self, model: &MenuModel) {
        let engine = &self.hub.engine;
        // The route, the turn and the draft are the shell's too: its own
        // controllers republish them (a turn the thread does not run is
        // not running), so the model reads what is published.
        let published = |key: &str| self.hub.published(key);
        let model = &MenuModel {
            draft_route: published("route")["kind"] == "draft",
            running: published("turn")["running"] == true,
            draft: !published("composer")["text"]
                .as_str()
                .unwrap_or_default()
                .trim()
                .is_empty(),
            ..model.clone()
        };
        let bound = effective(&model.rules, false);
        let mut expected = serde_json::Map::new();
        for row in Commands::of(engine).rows() {
            let mut entry = json!({"title": row.title, "enabled": row.enabled});
            for (place, focus) in PLACES.iter().zip(FOCUSES) {
                entry[*place] = json!(model.key(&bound, &row.command, focus));
            }
            expected.insert(row.command.clone(), entry);
        }
        let menu = self.keymap.menu();
        assert_eq!(menu, Json::Object(expected), "the menu bar's commands");
        let shown = json::from_value(engine, &engine.read_by_name(self.object, "menu"));
        assert_eq!(shown, menu, "what the bricks read");
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 32, ..ProptestConfig::default() })]

    #[test]
    fn the_menu_bar_settles_on_what_building_it_from_scratch_shows(
        ops in proptest::collection::vec(menu_op(), 1..20),
    ) {
        let mut model = MenuModel::default();
        let world = MenuWorld::new(&model);
        world.check(&model);
        for op in ops {
            world.step(&mut model, op);
            world.check(&model);
        }
    }
}
