//! The pure state machines desktop-qt's property tests held, ported with
//! the mobile-qt retirement (hal-c2#2072): ConnectionGrace
//! (tst_ConnectionGraceProp.cpp), ComputerNotice (tst_ComputerNoticeProp.cpp)
//! and the release-notes laws of DesktopUpdater (tst_DesktopUpdaterProp.cpp).

use std::collections::BTreeMap;

use hal_c2_shell::controllers::computer_notice::{Computer, Rules};
use hal_c2_shell::controllers::connection_health::Grace;
use hal_c2_shell::desktop_update::{NIGHTLY, NoteSource, normalize_release_notes};
use proptest::prelude::*;

// --- ConnectionGrace ------------------------------------------------------

/// What the controller makes of each of the client's phases: the icon's
/// state it publishes (ConnectionHealthController::update).
const PHASES: [(&str, &str); 7] = [
    ("connecting", "connecting"),
    ("connected", "ready"),
    ("retrying", "retrying"),
    ("offline", "offline"),
    ("refused", "needsPairing"),
    ("blocked", "blocked"),
    ("shellProblem", "blocked"),
];

fn coming_up(state: &str) -> bool {
    state == "connecting" || state == "retrying"
}

#[derive(Clone, Debug)]
enum GraceOp {
    Phase(usize),
    /// The grace's timer runs out; it runs only while a reconnect settles.
    Expires,
}

fn grace_op() -> impl Strategy<Value = GraceOp> {
    prop_oneof![
        3 => (0..PHASES.len()).prop_map(GraceOp::Phase),
        1 => Just(GraceOp::Expires),
    ]
}

/// What the user is promised: a connection is held back only while it comes
/// back up within the grace since it was last connected, never before it
/// first was, and never once a problem or the grace's end spent it.
struct GraceModel {
    state: &'static str,
    ever_connected: bool,
    /// Connected since the last problem and the grace's last end.
    since_connected: bool,
}

impl GraceModel {
    fn settling(&self) -> bool {
        self.ever_connected && self.since_connected && coming_up(self.state)
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 256, ..ProptestConfig::default() })]

    #[test]
    fn a_connection_is_held_back_only_while_it_comes_back_within_the_grace(
        ops in proptest::collection::vec(grace_op(), 0..60)
    ) {
        // A fresh launch: connecting, never connected.
        let mut grace = Grace::default().see("connecting");
        prop_assert!(!grace.settling());
        let mut model = GraceModel { state: "connecting", ever_connected: false, since_connected: false };
        for op in ops {
            match op {
                GraceOp::Phase(n) => {
                    let state = PHASES[n].1;
                    model.state = state;
                    if state == "ready" {
                        model.ever_connected = true;
                        model.since_connected = true;
                    } else if !coming_up(state) {
                        model.since_connected = false;
                    }
                    grace = grace.see(state);
                }
                GraceOp::Expires => {
                    if !model.settling() {
                        continue;
                    }
                    model.since_connected = false;
                    grace = grace.expire();
                    prop_assert!(!grace.settling());
                }
            }
            prop_assert_eq!(grace.settling(), model.settling());
            if !model.ever_connected {
                prop_assert!(!grace.settling());
            }
        }
    }
}

// --- ComputerNotice -------------------------------------------------------

const COMPUTERS: [&str; 3] = ["a", "b", "c"];

#[derive(Clone, Debug)]
struct Seen {
    online: bool,
    updating: bool,
    trying: bool,
    local: bool,
    down_since: i64,
}

#[derive(Clone, Debug)]
enum NoticeOp {
    /// The cluster says what a computer is now.
    See {
        id: usize,
        online: bool,
        updating: bool,
        trying: bool,
        local: bool,
    },
    Forget(usize),
    /// The user opens a thread on another computer, or on none.
    Show(usize),
    Advance(usize),
}

const ADVANCES: [i64; 7] = [0, 500, 1_999, 2_000, 10_000, 7_999, 8_000];

fn notice_op() -> impl Strategy<Value = NoticeOp> {
    prop_oneof![
        4 => (0..3usize, any::<bool>(), any::<bool>(), any::<bool>(), any::<bool>())
            .prop_map(|(id, online, updating, trying, local)| NoticeOp::See { id, online, updating, trying, local }),
        1 => (0..3usize).prop_map(NoticeOp::Forget),
        1 => (0..4usize).prop_map(NoticeOp::Show),
        2 => (0..ADVANCES.len()).prop_map(NoticeOp::Advance),
    ]
}

/// (kind, can reconnect, can disconnect)
type View = (&'static str, bool, bool);

#[derive(Default)]
struct NoticeModel {
    now: i64,
    computers: BTreeMap<String, Seen>,
    shown: String,
}

impl NoticeModel {
    /// The kind shown, empty in the grace; none while the shown one is up.
    fn kind(&self) -> Option<&'static str> {
        let computer = self.computers.get(&self.shown)?;
        if self.shown.is_empty() || computer.online {
            return None;
        }
        Some(if !computer.trying {
            "offline"
        } else if computer.updating {
            "updating"
        } else if self.now - computer.down_since >= Rules::GRACE_MS {
            "reconnecting"
        } else {
            ""
        })
    }

    fn view(&self) -> Option<View> {
        let kind = self.kind()?;
        let computer = &self.computers[&self.shown];
        let disconnect = !computer.local
            && self.now - computer.down_since >= Rules::DISCONNECT_MS
            && kind != "updating";
        Some((kind, kind == "offline", disconnect))
    }

    fn next_deadline(&self) -> Option<i64> {
        self.kind()?;
        let since = self.computers[&self.shown].down_since;
        [since + Rules::GRACE_MS, since + Rules::DISCONNECT_MS]
            .into_iter()
            .find(|&deadline| deadline > self.now)
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 256, ..ProptestConfig::default() })]

    /// The thread's notice follows its computer's state, and a plain
    /// reconnect waits two seconds, and a disconnect 20.
    #[test]
    fn the_notice_follows_the_shown_computer(ops in proptest::collection::vec(notice_op(), 0..60)) {
        let mut rules = Rules::default();
        let mut model = NoticeModel::default();
        for op in ops {
            let before_view = model.view();
            let before_shown = model.shown.clone();
            let changed = match op {
                NoticeOp::See { id, online, updating, trying, local } => {
                    let id = COMPUTERS[id];
                    let seen = model.computers.entry(id.to_owned()).or_insert(Seen {
                        online: true, updating: false, trying: true, local: false, down_since: 0,
                    });
                    if !online && seen.online {
                        seen.down_since = model.now;
                    }
                    *seen = Seen { online, updating, trying, local, down_since: seen.down_since };
                    rules.see(
                        Computer {
                            id: id.into(),
                            label: format!("Computer {id}"),
                            online,
                            updating,
                            trying,
                            local,
                        },
                        model.now,
                    )
                }
                NoticeOp::Forget(id) => {
                    model.computers.remove(COMPUTERS[id]);
                    rules.forget(COMPUTERS[id], model.now)
                }
                NoticeOp::Show(id) => {
                    model.shown = ["", "a", "b", "c"][id].to_owned();
                    rules.show(&model.shown, model.now)
                }
                NoticeOp::Advance(by) => {
                    model.now += ADVANCES[by];
                    rules.advance(model.now)
                }
            };
            let expected = model.view();
            let notice = rules.notice();
            prop_assert_eq!(notice.is_some(), expected.is_some());
            if let (Some(notice), Some((kind, reconnect, disconnect))) = (notice, expected) {
                prop_assert_eq!(notice.kind.as_str(), kind);
                prop_assert_eq!(notice.can_reconnect, reconnect);
                prop_assert_eq!(notice.can_disconnect, disconnect);
                prop_assert_eq!(&notice.environment_id, &model.shown);
                prop_assert_eq!(notice.title.is_empty(), kind.is_empty());
            }
            prop_assert_eq!(rules.next_deadline(model.now), model.next_deadline());
            // Each step says whether it changed.
            prop_assert_eq!(
                changed,
                before_view != expected || (before_view.is_some() && before_shown != model.shown)
            );
        }
    }
}

// --- Release notes --------------------------------------------------------

/// Lines drawn from GitHub's release markup.
fn notes_of(lines: &[usize]) -> String {
    let long = format!("- {}", "x".repeat(300));
    let kinds: [String; 10] = [
        "## What's Changed".into(),
        "* **Faster** threads by @maria in [#12](https://github.com/hal-c2/hal-c2/pull/12)".into(),
        "- Fix the sidebar".into(),
        long,
        "<ul><li>Markup change</li></ul>".into(),
        "Full diff: https://github.com/hal-c2/hal-c2/compare/a...b".into(),
        "## New Contributors".into(),
        "* @maria made their first contribution".into(),
        "**Full Changelog**: https://github.com/hal-c2/hal-c2/compare/v1...v2".into(),
        String::new(),
    ];
    lines
        .iter()
        .map(|line| kinds[line % kinds.len()].clone())
        .collect::<Vec<_>>()
        .join("\n")
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 256, ..ProptestConfig::default() })]

    /// Release notes keep at most six releases of at most eight short plain
    /// changes.
    #[test]
    fn release_notes_are_short_plain_lines(
        releases in proptest::collection::vec(proptest::collection::vec(0usize..100, 0..14), 0..9)
    ) {
        let sources: Vec<NoteSource> = releases
            .iter()
            .enumerate()
            .map(|(i, lines)| NoteSource {
                version: format!("1.4.0-nightly.202609{:02}.1", i + 1),
                note: notes_of(lines),
            })
            .collect();
        let notes = normalize_release_notes(&sources, NIGHTLY);
        prop_assert!(notes.release_notes.len() <= 6);
        prop_assert!(notes.omitted_release_count >= 0);
        prop_assert!(notes.release_notes.len() as i64 + notes.omitted_release_count <= sources.len() as i64);
        for note in &notes.release_notes {
            prop_assert!(!note.items.is_empty());
            prop_assert!(note.items.len() <= 8);
            prop_assert!(note.total_items >= note.items.len() as i64);
            for item in &note.items {
                prop_assert!(item.chars().count() <= 220);
                prop_assert!(!item.contains("]("));
                prop_assert!(!item.contains("**"));
                prop_assert!(!item.contains("/compare/"));
                prop_assert!(!item.contains('<'));
            }
        }
    }
}
