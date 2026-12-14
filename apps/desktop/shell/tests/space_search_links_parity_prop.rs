//! A Space's search and its links (`Search`, `Links`) as the user types, opens
//! and closes the links and the MC writes, against a model of what they
//! should see; the retired Qt client's SpaceSearchLinksProp.
//!
//! Each answer the fake MC sends says what it was asked and how many writes it
//! had seen. After each step the search shows only rows for the query typed
//! now (or, while a newer one is out, the last one's), none once a search is
//! refused, the links only the shown page's, loading only while the newest
//! question is out, and no answer older than the dead links already shown
//! replaces them. A refresh while its question is out asks nothing then and
//! once more after the answer. Once a refresh is asked and every answer comes
//! in, newest first, each list is the MC's answer as it is now.

use hal_c2_shell::controllers::space::history::Request;
use hal_c2_shell::controllers::space::links::Links;
use hal_c2_shell::controllers::space::reveal::Reveal;
use hal_c2_shell::controllers::space::search::Search;
use proptest::prelude::*;
use serde_json::{Value, json};

type Entity = serde_json::Map<String, Value>;

const QUERIES: [&str; 5] = ["", "alpha", " alpha ", "beta", "  "];
const PAGES: [&str; 2] = ["page-1", "page-2"];

#[derive(Clone, Copy, Debug, PartialEq)]
enum Kind {
    Search,
    Page,
    Dead,
}

#[derive(Clone, Debug)]
enum Op {
    Type(usize),
    ClearSearch,
    OpenLinks(usize),
    CloseLinks,
    Leave,
    Write,
    Answer(usize, bool),
    Settle,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => (0usize..5).prop_map(Op::Type),
        1 => Just(Op::ClearSearch),
        1 => (0usize..2).prop_map(Op::OpenLinks),
        1 => Just(Op::CloseLinks),
        1 => Just(Op::Leave),
        2 => Just(Op::Write),
        3 => (0usize..8, proptest::bool::weighted(0.8)).prop_map(|(i, ok)| Op::Answer(i, !ok)),
        1 => Just(Op::Settle),
    ]
}

fn answer_to(writes: usize, kind: Kind, payload: &Value) -> Entity {
    let seen = writes.to_string();
    let value = match kind {
        Kind::Search => json!({"results": [{
            "pageId": "page-1",
            "title": payload["query"],
            "snippet": seen,
            "matchedIn": "title",
        }]}),
        Kind::Page => json!({
            "outgoing": [{"blockId": "b1", "raw": seen, "targetTitle": payload["pageId"]}],
            "backlinks": [{"sourcePageId": "page-3", "sourceTitle": payload["pageId"], "snippet": seen}],
        }),
        Kind::Dead => json!({"deadLinks": [{"raw": seen}]}),
    };
    value.as_object().unwrap().clone()
}

struct Waiting {
    kind: Kind,
    token: i64,
    answer: Entity,
}

#[derive(Default)]
struct World {
    search: Search,
    links: Links,
    // The model.
    query: String,
    shown: String,
    // The page last opened: `close` hides its links but keeps the id,
    // only `clear` forgets it.
    opened: String,
    writes: usize,
    // The questions out.
    waiting: Vec<Waiting>,
    // The newest question of each kind still out (0 for none), and whether
    // the last question of each was refused.
    live_search: i64,
    live_page: i64,
    live_dead: i64,
    search_refused: bool,
    page_refused: bool,
    dead_refused: bool,
    // How many writes the dead links shown had seen, -1 before any.
    dead_seen: i64,
}

fn column(rows: &[serde_json::Map<String, Value>], key: &str) -> Vec<String> {
    rows.iter()
        .map(|row| {
            row.get(key)
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned()
        })
        .collect()
}

impl World {
    fn new() -> World {
        World {
            dead_seen: -1,
            ..World::default()
        }
    }

    fn ask(&mut self, kind: Kind, request: Option<Request>) {
        let Some(request) = request else { return };
        match kind {
            Kind::Search => {
                self.live_search = request.token;
                self.search_refused = false;
            }
            Kind::Page => {
                self.live_page = request.token;
                self.page_refused = false;
            }
            Kind::Dead => self.live_dead = request.token,
        }
        self.waiting.push(Waiting {
            kind,
            token: request.token,
            answer: answer_to(self.writes, kind, &request.payload),
        });
    }

    fn check(&mut self) {
        let query = self.query.trim().to_owned();
        assert_eq!(self.search.query(), self.query);
        assert_eq!(self.search.active(), !query.is_empty());
        assert_eq!(self.search.loading(), self.live_search != 0);
        assert_eq!(self.search.failed(), self.search_refused);
        // The last query's rows stay while a newer one is out, so typing
        // doesn't flicker; otherwise every row is the current query's.
        let results = self.search.results();
        if self.live_search == 0 {
            for title in column(&results, "title") {
                assert_eq!(title, query);
            }
        }
        if self.search_refused || query.is_empty() {
            assert!(results.is_empty());
        }

        assert_eq!(self.links.shown(), !self.shown.is_empty());
        assert_eq!(self.links.page_id(), self.opened);
        assert_eq!(
            self.links.loading(),
            self.live_page != 0 || self.live_dead != 0
        );
        assert_eq!(self.links.failed(), self.page_refused || self.dead_refused);
        for page in column(&self.links.outgoing(), "targetTitle") {
            assert_eq!(page, self.opened);
        }
        for page in column(&self.links.backlinks(), "sourceTitle") {
            assert_eq!(page, self.opened);
        }
        let dead = column(&self.links.dead_links(), "raw");
        assert!(dead.len() <= 1);
        let seen = dead.first().map_or(-1, |raw| raw.parse::<i64>().unwrap());
        assert!(seen <= self.writes as i64);
        if seen >= 0 {
            assert!(seen >= self.dead_seen);
            self.dead_seen = seen;
        }
    }

    /// The MC answers one question; an answer asks what a refresh wanted
    /// meanwhile, and a refusal is said only for the question asked last.
    fn answer(&mut self, index: usize, refuse: bool) {
        let Waiting {
            kind,
            token,
            answer,
        } = self.waiting.remove(index);
        let current = match kind {
            Kind::Search => token == self.live_search,
            Kind::Page => token == self.live_page,
            Kind::Dead => token == self.live_dead,
        };
        let before = self.visible();
        if current {
            match kind {
                Kind::Search => {
                    self.live_search = 0;
                    self.search_refused = refuse;
                }
                Kind::Page => {
                    self.live_page = 0;
                    self.page_refused = refuse;
                }
                Kind::Dead => {
                    self.live_dead = 0;
                    self.dead_refused = refuse;
                }
            }
        }
        let next = match (kind, refuse) {
            (Kind::Search, true) => {
                assert_eq!(self.search.receive_failed(token), current);
                None
            }
            (Kind::Page, true) => {
                assert_eq!(self.links.receive_page_failed(token), current);
                None
            }
            (Kind::Dead, true) => {
                assert_eq!(self.links.receive_dead_failed(token), current);
                None
            }
            (Kind::Search, false) => self.search.receive(token, &answer),
            (Kind::Page, false) => self.links.receive_page(token, &answer),
            (Kind::Dead, false) => self.links.receive_dead(token, &answer),
        };
        if !current {
            assert!(next.is_none());
            // An answer to a question since replaced leaves every row as it
            // was, even one naming the page shown now.
            assert_eq!(self.visible(), before);
        }
        self.ask(kind, next);
    }

    /// Every row shown, and whether a failure is.
    fn visible(&self) -> (Vec<Vec<Entity>>, bool, bool) {
        (
            vec![
                self.search.results(),
                self.links.outgoing(),
                self.links.backlinks(),
                self.links.dead_links(),
            ],
            self.search.failed(),
            self.links.failed(),
        )
    }

    /// What the controller asks after the MC writes. A question already out is
    /// not asked again yet.
    fn refresh(&mut self) {
        let dead = self.links.refresh_dead();
        assert!(self.live_dead == 0 || dead.is_none());
        self.ask(Kind::Dead, dead);
        let search = self.search.refresh();
        assert!(self.live_search == 0 || search.is_none());
        self.ask(Kind::Search, search);
        let page = self.links.refresh_page();
        assert!(self.live_page == 0 || page.is_none());
        self.ask(Kind::Page, page);
    }

    fn step(&mut self, op: Op) {
        match op {
            Op::Type(i) => {
                self.query = QUERIES[i].to_owned();
                if self.query.trim().is_empty() {
                    self.live_search = 0;
                    self.search_refused = false;
                }
                let request = self.search.set_query(QUERIES[i]);
                self.ask(Kind::Search, request);
            }
            Op::ClearSearch => {
                self.query.clear();
                self.live_search = 0;
                self.search_refused = false;
                self.search.clear();
            }
            Op::OpenLinks(i) => {
                self.shown = PAGES[i].to_owned();
                self.opened = PAGES[i].to_owned();
                let (page, dead) = self.links.open(PAGES[i]);
                self.ask(Kind::Page, page);
                self.ask(Kind::Dead, dead);
            }
            Op::CloseLinks => {
                self.shown.clear();
                self.live_page = 0;
                self.page_refused = false;
                self.links.close();
            }
            // The user leaves the Space and comes back: everything shown
            // goes, and the controller asks for the dead links again.
            Op::Leave => {
                self.query.clear();
                self.shown.clear();
                self.opened.clear();
                self.live_search = 0;
                self.live_page = 0;
                self.live_dead = 0;
                self.search_refused = false;
                self.page_refused = false;
                self.dead_refused = false;
                self.dead_seen = -1;
                self.search.clear();
                self.links.clear();
                let dead = self.links.refresh_dead();
                self.ask(Kind::Dead, dead);
            }
            Op::Write => {
                self.writes += 1;
                self.refresh();
            }
            Op::Answer(pick, refuse) => {
                if !self.waiting.is_empty() {
                    let index = pick % self.waiting.len();
                    self.answer(index, refuse);
                }
            }
            // A refresh, then every answer in, newest first: each list is the
            // MC's as it is now.
            Op::Settle => {
                self.refresh();
                while !self.waiting.is_empty() {
                    self.answer(self.waiting.len() - 1, false);
                }
                self.check();
                let seen = self.writes.to_string();
                assert!(!self.search.loading());
                assert!(!self.links.loading());
                assert!(!self.links.failed());
                assert_eq!(column(&self.links.dead_links(), "raw"), vec![seen.clone()]);
                let query = self.query.trim();
                let results = column(&self.search.results(), "snippet");
                assert_eq!(
                    results,
                    if query.is_empty() {
                        vec![]
                    } else {
                        vec![seen.clone()]
                    }
                );
                let outgoing = column(&self.links.outgoing(), "raw");
                // A closed page's rows are kept but hidden (`shown` is false),
                // and a refresh asks for nothing for them.
                if !self.shown.is_empty() {
                    assert_eq!(outgoing, vec![seen.clone()]);
                    assert_eq!(column(&self.links.backlinks(), "snippet"), vec![seen]);
                } else if self.opened.is_empty() {
                    assert!(outgoing.is_empty());
                    assert!(self.links.backlinks().is_empty());
                }
            }
        }
        self.check();
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 128, ..ProptestConfig::default() })]

    #[test]
    fn search_and_links_show_what_was_asked_last_whatever_order_the_answers_come_in(
        ops in proptest::collection::vec(op(), 1..50)
    ) {
        let mut world = World::new();
        for op in ops {
            world.step(op);
        }
    }
}

/// A refresh after a failed read asks again, and the failure stops showing
/// while the new question is out (it came back only with the old answer).
#[test]
fn a_page_read_that_failed_is_not_failed_while_it_is_asked_again() {
    let mut links = Links::default();
    let (page, _dead) = links.open("page-1");
    let page = page.unwrap();
    assert!(links.receive_page_failed(page.token));
    assert!(links.failed());
    let again = links.refresh_page().unwrap();
    assert!(!links.failed());
    assert!(links.loading());
    assert!(links.receive_page_failed(again.token));
    assert!(links.failed());
}

#[derive(Clone, Debug)]
enum RevealOp {
    Request {
        page: usize,
        block: usize,
    },
    Settle {
        page: usize,
        waiting_for_page: bool,
        present: Vec<usize>,
        loaded: bool,
    },
    Clear,
}

fn reveal_op() -> impl Strategy<Value = RevealOp> {
    prop_oneof![
        3 => (0usize..3, 0usize..4).prop_map(|(page, block)| RevealOp::Request { page, block }),
        4 => (
            0usize..3,
            any::<bool>(),
            proptest::collection::vec(1usize..4, 0..3),
            any::<bool>(),
        )
            .prop_map(|(page, waiting_for_page, present, loaded)| RevealOp::Settle {
                page,
                waiting_for_page,
                present,
                loaded,
            }),
        1 => Just(RevealOp::Clear),
    ]
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 128, ..ProptestConfig::default() })]

    #[test]
    fn reveal_settles_without_stale_blocks_and_with_monotonic_seq(
        ops in proptest::collection::vec(reveal_op(), 1..60)
    ) {
        let pages = ["", "p1", "p2"];
        let blocks = ["", "b1", "b2", "b3"];

        let mut reveal = Reveal::default();
        let mut last_seq = 0i32;
        let mut model_pending: Option<(&str, &str)> = None;
        let mut model_shown: Option<(&str, &str)> = None;

        for op in ops {
            match op {
                RevealOp::Request { page, block } => {
                    let p = pages[page];
                    let b = blocks[block];
                    reveal.request(p, b);
                    model_shown = None;
                    model_pending = if !p.is_empty() && !b.is_empty() {
                        Some((p, b))
                    } else {
                        None
                    };
                }
                RevealOp::Clear => {
                    reveal.clear();
                    model_pending = None;
                    model_shown = None;
                }
                RevealOp::Settle {
                    page,
                    waiting_for_page,
                    present,
                    loaded,
                } => {
                    let p = pages[page];
                    let has_block = |id: &str| present.iter().any(|&i| blocks[i] == id);
                    let resolved_now = reveal.settle(p, waiting_for_page, loaded, has_block);

                    // Update reference model.
                    let mut expected_resolved = false;
                    if let Some((pend_p, pend_b)) = model_pending {
                        if pend_p == p {
                            if has_block(pend_b) {
                                model_pending = None;
                                model_shown = Some((pend_p, pend_b));
                                last_seq += 1;
                                expected_resolved = true;
                            } else if loaded {
                                model_pending = None;
                                model_shown = None;
                            }
                        } else if !waiting_for_page && loaded {
                            model_pending = None;
                            model_shown = None;
                        }
                    } else if let Some((shown_p, _)) = model_shown
                        && shown_p != p
                    {
                        model_shown = None;
                    }
                    prop_assert_eq!(resolved_now, expected_resolved);
                }
            }

            prop_assert_eq!(reveal.seq(), last_seq);
            prop_assert_eq!(reveal.pending(), model_pending.is_some());
            prop_assert_eq!(
                reveal.block_id(),
                model_shown.map(|(_, b)| b).unwrap_or("")
            );
        }
    }
}
