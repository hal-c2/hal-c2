//! A page's history as the user looks through it (`History`), against a model
//! of what they should see; the retired Qt client's SpaceHistoryProp.
//!
//! The model keeps the MC's versions of two pages, the page whose history is
//! shown and the version being read. The user opens and closes histories,
//! asks for more and reads versions while the MC writes new ones (each asked
//! about, as the controller does) and answers come late, out of order, or as
//! refusals. After each step the rows hold only the shown page's versions,
//! newest first and none twice; at most one stretch is on its way; and an
//! answer to anything since replaced changes nothing. Once every answer is in
//! and none was refused, the rows are the page's newest versions, whatever
//! raced whatever. A refresh that reaches a row already held never leaves
//! fewer rows, though the MC sends only so many at once.

use std::cell::RefCell;
use std::collections::HashMap;

use hal_c2_shell::controllers::space::history::{History, Next};
use proptest::prelude::*;
use serde_json::{Value, json};

type Entity = serde_json::Map<String, Value>;

const PAGES: [&str; 2] = ["page-1", "page-2"];
const IMAGE: &str = "image-1";
/// What the fake MC sends when not told how many, small enough to page through.
const STRETCH: i64 = 3;
const MAX_VERSIONS: usize = 12;
/// The most the fake MC sends at once, below what a refresh asks for.
const MOST: i64 = 5;

#[derive(Clone, Debug)]
enum Op {
    Open(usize),
    Close,
    Write(usize),
    More,
    Answer(usize, bool),
    Settle,
    Read(usize),
    Back,
    Repaint(usize),
    AnswerRead(usize, bool),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        1 => (0usize..2).prop_map(Op::Open),
        1 => Just(Op::Close),
        3 => (0usize..2).prop_map(Op::Write),
        1 => Just(Op::More),
        3 => (0usize..8, proptest::bool::weighted(0.2)).prop_map(|(i, r)| Op::Answer(i, r)),
        1 => Just(Op::Settle),
        1 => (0usize..8).prop_map(Op::Read),
        1 => Just(Op::Back),
        1 => (0usize..3).prop_map(Op::Repaint),
        1 => (0usize..8, proptest::bool::weighted(0.2)).prop_map(|(i, r)| Op::AnswerRead(i, r)),
    ]
}

struct Waiting {
    token: i64,
    answer: Entity,
    from_the_top: bool,
}

struct World {
    // The model.
    versions: HashMap<&'static str, Vec<i64>>,
    seq: i64,
    shown: String,
    /// Reads asked for and not yet answered (each read's id and the version
    /// it asked for), the one on screen, the version it asked for, and
    /// whether it came.
    reads: Vec<(i64, i64)>,
    next_read: i64,
    reading: i64,
    reading_version: i64,
    arrived: bool,
    // The history and what is out.
    history: History,
    address: RefCell<String>,
    waiting: Vec<Waiting>,
    read_tokens: HashMap<i64, i64>,
    live: i64,
    missed: bool,
}

fn answer_to(all: &[i64], payload: &Value) -> Entity {
    let before = payload.get("before").and_then(Value::as_i64).unwrap_or(-1);
    let limit = payload
        .get("limit")
        .and_then(Value::as_i64)
        .unwrap_or(STRETCH)
        .min(MOST) as usize;
    let mut shown: Vec<Value> = Vec::new();
    let mut next = Value::Null;
    for &version in all.iter().rev() {
        if before >= 0 && version >= before {
            continue;
        }
        if shown.len() == limit {
            next = shown.last().unwrap()["version"].clone();
            break;
        }
        shown.push(json!({"version": version, "at": "2026-09-23T10:00:00Z"}));
    }
    json!({"versions": shown, "nextBefore": next})
        .as_object()
        .unwrap()
        .clone()
}

impl World {
    fn new() -> World {
        World {
            versions: HashMap::new(),
            seq: 0,
            shown: String::new(),
            reads: Vec::new(),
            next_read: 0,
            reading: -1,
            reading_version: -1,
            arrived: false,
            history: History::new(),
            address: RefCell::new(String::new()),
            waiting: Vec::new(),
            read_tokens: HashMap::new(),
            live: 0,
            missed: false,
        }
    }

    /// Sends what the history asked for, as the MC reads it at this moment.
    fn ask(&mut self, request: Next) {
        let Some(request) = request else { return };
        assert_eq!(self.live, 0);
        self.live = request.token;
        let page = request.payload["pageId"].as_str().unwrap().to_owned();
        let all = self
            .versions
            .get(page.as_str())
            .cloned()
            .unwrap_or_default();
        self.waiting.push(Waiting {
            token: request.token,
            answer: answer_to(&all, &request.payload),
            from_the_top: request.payload.get("before").is_none(),
        });
    }

    fn rows(&self) -> Vec<i64> {
        self.history
            .versions()
            .iter()
            .map(|row| row["version"].as_i64().unwrap())
            .collect()
    }

    fn blocks(&self) -> Vec<serde_json::Map<String, Value>> {
        let address = self.address.borrow().clone();
        self.history.blocks(&|_| String::new(), &|id| {
            let mut row = serde_json::Map::new();
            row.insert("imageId".into(), json!(id));
            row.insert("imageUrl".into(), json!(address));
            row
        })
    }

    fn check(&self) {
        assert_eq!(self.history.page_id(), self.shown);
        assert_eq!(self.history.shown(), !self.shown.is_empty());
        assert_eq!(self.history.loading(), self.live != 0);
        let rows = self.rows();
        let all: &[i64] = self
            .versions
            .get(self.shown.as_str())
            .map_or(&[], Vec::as_slice);
        assert!(rows.windows(2).all(|w| w[0] > w[1]));
        for version in &rows {
            assert!(all.contains(version));
        }
        assert_eq!(self.history.reading(), self.reading >= 0);
        assert_eq!(self.history.version().is_empty(), !self.arrived);
        assert_eq!(self.blocks().len(), usize::from(self.arrived));
        if self.arrived {
            // The version on screen is the latest read's, not a late one's.
            let version = self.history.version();
            assert_eq!(version["version"], json!(self.reading_version));
            assert_eq!(version["title"], json!(format!("Read {}", self.reading)));
        }
        // The image of the version being read wants an address only while it is read.
        let images = self.history.images_read();
        assert_eq!(
            images,
            if self.arrived {
                vec![IMAGE.to_owned()]
            } else {
                vec![]
            }
        );
    }

    fn answer(&mut self, index: usize, refuse: bool) {
        let waiting = self.waiting.remove(index);
        let live = waiting.token == self.live;
        let held = self.rows();
        let keeps = live
            && !refuse
            && waiting.from_the_top
            && waiting
                .answer
                .get("nextBefore")
                .and_then(Value::as_i64)
                .is_some_and(|before| held.contains(&before));
        if live {
            self.live = 0;
            if refuse {
                self.missed = true;
            } else if waiting.from_the_top {
                self.missed = false;
            }
        }
        let next = if refuse {
            self.history.receive_failed(waiting.token)
        } else {
            self.history.receive(waiting.token, &waiting.answer)
        };
        self.ask(next);
        // An answer to something since replaced changes nothing.
        if !live {
            assert_eq!(self.rows(), held);
        }
        if keeps {
            assert!(self.rows().len() >= held.len());
        }
    }

    fn step(&mut self, op: Op) {
        match op {
            Op::Open(i) => {
                self.shown = PAGES[i].to_owned();
                self.reading = -1;
                self.arrived = false;
                self.live = 0;
                self.missed = false;
                let request = self.history.open(PAGES[i]);
                self.ask(request);
            }
            Op::Close => {
                self.shown.clear();
                self.reading = -1;
                self.arrived = false;
                self.live = 0;
                self.missed = false;
                self.history.close();
            }
            Op::Write(i) => {
                let page = PAGES[i];
                if self.versions.get(page).map_or(0, Vec::len) >= MAX_VERSIONS {
                    return;
                }
                self.seq += 1;
                self.versions.entry(page).or_default().push(self.seq);
                if self.shown == page {
                    let request = self.history.refresh();
                    self.ask(request);
                }
            }
            Op::More => {
                let request = self.history.more();
                self.ask(request);
            }
            Op::Answer(pick, refuse) => {
                if !self.waiting.is_empty() {
                    let index = pick % self.waiting.len();
                    self.answer(index, refuse);
                }
            }
            // Every answer in, none refused: the rows are the page's newest versions.
            Op::Settle => {
                while !self.waiting.is_empty() {
                    self.answer(0, false);
                }
                self.check();
                if self.shown.is_empty() || self.missed {
                    return;
                }
                let newest: Vec<i64> = self
                    .versions
                    .get(self.shown.as_str())
                    .map_or(Vec::new(), |all| all.iter().rev().copied().collect());
                let rows = self.rows();
                assert_eq!(rows, newest[..rows.len()]);
                assert_eq!(rows.is_empty(), newest.is_empty());
                assert_eq!(self.history.has_more(), rows.len() < newest.len());
            }
            Op::Read(pick) => {
                if self.shown.is_empty() {
                    return;
                }
                self.reads.push((self.next_read, pick as i64));
                self.reading = self.next_read;
                self.reading_version = pick as i64;
                self.arrived = false;
                let request = self.history.read(pick as i64);
                self.read_tokens.insert(self.next_read, request.token);
                self.next_read += 1;
            }
            Op::Back => {
                self.reading = -1;
                self.arrived = false;
                self.history.stop_reading();
            }
            // An address comes, whatever the history is doing: the version
            // being read says so and nothing else changes.
            Op::Repaint(address) => {
                *self.address.borrow_mut() = address.to_string();
                self.check();
                if self.arrived {
                    assert_eq!(self.blocks()[0]["imageUrl"], json!(address.to_string()));
                }
            }
            Op::AnswerRead(pick, refuse) => {
                if self.reads.is_empty() {
                    return;
                }
                let at = pick % self.reads.len();
                let (read, version) = self.reads.remove(at);
                if read == self.reading {
                    self.arrived = !refuse;
                    if refuse {
                        self.reading = -1;
                    }
                }
                let token = self.read_tokens.remove(&read).unwrap();
                if refuse {
                    self.history.failed_version(token);
                } else {
                    let answer = json!({
                        "version": version,
                        "at": "2026-09-23T10:00:00Z",
                        "title": format!("Read {read}"),
                        "blocks": [{"id": "b1", "kind": "image", "imageId": IMAGE}],
                    });
                    self.history
                        .receive_version(token, answer.as_object().unwrap());
                }
            }
        }
        self.check();
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 128, ..ProptestConfig::default() })]

    #[test]
    fn the_versions_shown_are_the_shown_pages_whatever_order_the_answers_come_in(
        ops in proptest::collection::vec(op(), 1..60)
    ) {
        let mut world = World::new();
        for op in ops {
            world.step(op);
        }
    }
}
