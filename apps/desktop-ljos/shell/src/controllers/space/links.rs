//! Page links (outgoing + backlinks) and Space-wide dead links state
//! (`space.page.links`, `space.links.dead`).
//!
//! Pure state machine matching `history.rs`: tracks independent stale tokens
//! for page-level links and Space-wide dead links.

use std::collections::{HashMap, HashSet};

use serde_json::{Value, json};

use super::history::Request;
use super::rows::Row;
use super::stream::{Entity, text};

fn str_field(obj: &Entity, key: &str) -> String {
    obj.get(key)
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned()
}

fn bool_field(obj: &Entity, key: &str) -> bool {
    obj.get(key).and_then(Value::as_bool).unwrap_or(false)
}

/// Whether neither `page` nor a page above it is in the trash.
pub fn live_in(pages: &HashMap<String, Entity>, page: &Entity) -> bool {
    let mut seen = HashSet::new();
    let mut at = Some(page);
    while let Some(page) = at {
        if !text(page, "trashedAt").is_empty() {
            return false;
        }
        let parent = text(page, "parentPageId");
        if parent.is_empty() || !seen.insert(parent.clone()) {
            break;
        }
        at = pages.get(&parent);
    }
    true
}

/// What a link opens.
#[derive(Debug, PartialEq)]
pub enum Target {
    Live(String),
    /// The only pages it names are hidden by the trash.
    Trashed,
    Missing,
}

/// Resolves a link as the MC's `HalC2.Space.Links` does: by id, else the oldest
/// live page of the title, ignoring case, by `createdAt` then id.
pub fn resolve(pages: &HashMap<String, Entity>, page_id: &str, title: &str) -> Target {
    if let Some(page) = pages.get(page_id).filter(|_| !page_id.is_empty()) {
        return if live_in(pages, page) {
            Target::Live(page_id.to_owned())
        } else {
            Target::Trashed
        };
    }
    if title.is_empty() {
        return Target::Missing;
    }
    let folded = title.trim().to_lowercase();
    let named = || {
        pages.iter().filter(|(_, page)| {
            let title = text(page, "title");
            match title.trim() {
                "" => folded == "untitled",
                title => title.to_lowercase() == folded,
            }
        })
    };
    match named()
        .filter(|(_, page)| live_in(pages, page))
        .min_by_key(|(id, page)| (text(page, "createdAt"), id.as_str()))
    {
        Some((id, _)) => Target::Live(id.clone()),
        None if named().next().is_some() => Target::Trashed,
        None => Target::Missing,
    }
}

#[derive(Default)]
pub struct Links {
    shown: bool,
    page_id: String,
    outgoing: Vec<Row>,
    backlinks: Vec<Row>,
    dead_links: Vec<Row>,
    tokens: i64,
    page_token: i64,
    dead_token: i64,
    failed: bool,
    pub changed: bool,
}

impl Links {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn shown(&self) -> bool {
        self.shown
    }

    pub fn page_id(&self) -> &str {
        &self.page_id
    }

    pub fn loading(&self) -> bool {
        self.page_token != 0 || self.dead_token != 0
    }

    pub fn failed(&self) -> bool {
        self.failed
    }

    pub fn dead_count(&self) -> i32 {
        self.dead_links.len() as i32
    }

    pub fn outgoing(&self) -> Vec<Row> {
        self.outgoing.clone()
    }

    pub fn backlinks(&self) -> Vec<Row> {
        self.backlinks.clone()
    }

    pub fn dead_links(&self) -> Vec<Row> {
        self.dead_links.clone()
    }

    pub fn open(&mut self, page_id: &str) -> (Option<Request>, Option<Request>) {
        // Another page's links never show under this one.
        if self.page_id != page_id {
            self.outgoing.clear();
            self.backlinks.clear();
        }
        self.shown = true;
        self.page_id = page_id.to_owned();
        self.failed = false;
        self.changed = true;
        (self.request_page(), self.refresh_dead())
    }

    pub fn select_page(&mut self, page_id: &str) -> Option<Request> {
        if !self.shown {
            return None;
        }
        if self.page_id == page_id {
            return None;
        }
        self.page_id = page_id.to_owned();
        self.outgoing.clear();
        self.backlinks.clear();
        self.failed = false;
        self.changed = true;
        self.request_page()
    }

    pub fn refresh_page(&mut self) -> Option<Request> {
        if !self.shown {
            return None;
        }
        self.request_page()
    }

    pub fn refresh_dead(&mut self) -> Option<Request> {
        self.tokens += 1;
        self.dead_token = self.tokens;
        self.changed = true;
        Some(Request {
            token: self.dead_token,
            payload: json!({}),
        })
    }

    fn request_page(&mut self) -> Option<Request> {
        if self.page_id.is_empty() {
            self.page_token = 0;
            self.outgoing.clear();
            self.backlinks.clear();
            return None;
        }
        self.tokens += 1;
        self.page_token = self.tokens;
        self.changed = true;
        Some(Request {
            token: self.page_token,
            payload: json!({ "pageId": self.page_id }),
        })
    }

    pub fn close(&mut self) {
        if !self.shown && self.page_token == 0 {
            return;
        }
        self.shown = false;
        self.page_token = 0;
        self.failed = false;
        self.changed = true;
    }

    pub fn clear(&mut self) {
        self.shown = false;
        self.page_id.clear();
        self.outgoing.clear();
        self.backlinks.clear();
        self.dead_links.clear();
        self.page_token = 0;
        self.dead_token = 0;
        self.failed = false;
        self.changed = true;
    }

    pub fn receive_page(&mut self, token: i64, response: &Entity) {
        if token != self.page_token {
            return;
        }
        self.page_token = 0;
        self.failed = false;
        self.outgoing = response
            .get("outgoing")
            .and_then(Value::as_array)
            .map(|items| {
                items
                    .iter()
                    .enumerate()
                    .filter_map(|(i, v)| v.as_object().map(|o| (i, o)))
                    .map(|(i, item)| {
                        let block_id = str_field(item, "blockId");
                        let raw = str_field(item, "raw");
                        let mut row = Row::new();
                        row.insert("id".into(), json!(format!("out:{block_id}:{i}:{raw}")));
                        row.insert("blockId".into(), json!(block_id));
                        row.insert("kind".into(), json!(str_field(item, "kind")));
                        row.insert("raw".into(), json!(raw));
                        row.insert("label".into(), json!(str_field(item, "label")));
                        row.insert(
                            "targetPageId".into(),
                            json!(str_field(item, "targetPageId")),
                        );
                        row.insert("targetTitle".into(), json!(str_field(item, "targetTitle")));
                        row.insert("dead".into(), json!(bool_field(item, "dead")));
                        row.insert("reason".into(), json!(str_field(item, "reason")));
                        row
                    })
                    .collect()
            })
            .unwrap_or_default();

        self.backlinks = response
            .get("backlinks")
            .and_then(Value::as_array)
            .map(|items| {
                items
                    .iter()
                    .enumerate()
                    .filter_map(|(i, v)| v.as_object().map(|o| (i, o)))
                    .map(|(i, item)| {
                        let source_id = str_field(item, "sourcePageId");
                        let block_id = str_field(item, "blockId");
                        let mut row = Row::new();
                        row.insert(
                            "id".into(),
                            json!(format!("back:{source_id}:{block_id}:{i}")),
                        );
                        row.insert("sourcePageId".into(), json!(source_id));
                        row.insert("sourceTitle".into(), json!(str_field(item, "sourceTitle")));
                        row.insert("blockId".into(), json!(block_id));
                        row.insert("kind".into(), json!(str_field(item, "kind")));
                        row.insert("label".into(), json!(str_field(item, "label")));
                        row.insert("snippet".into(), json!(str_field(item, "snippet")));
                        row
                    })
                    .collect()
            })
            .unwrap_or_default();

        self.changed = true;
    }

    pub fn receive_page_failed(&mut self, token: i64) {
        if token != self.page_token {
            return;
        }
        self.page_token = 0;
        self.failed = true;
        self.changed = true;
    }

    pub fn receive_dead(&mut self, token: i64, response: &Entity) {
        if token != self.dead_token {
            return;
        }
        self.dead_token = 0;
        self.dead_links = response
            .get("deadLinks")
            .and_then(Value::as_array)
            .map(|items| {
                items
                    .iter()
                    .enumerate()
                    .filter_map(|(i, v)| v.as_object().map(|o| (i, o)))
                    .map(|(i, item)| {
                        let source_id = str_field(item, "sourcePageId");
                        let block_id = str_field(item, "blockId");
                        let raw = str_field(item, "raw");
                        let mut row = Row::new();
                        row.insert(
                            "id".into(),
                            json!(format!("dead:{source_id}:{block_id}:{i}:{raw}")),
                        );
                        row.insert("sourcePageId".into(), json!(source_id));
                        row.insert("sourceTitle".into(), json!(str_field(item, "sourceTitle")));
                        row.insert("blockId".into(), json!(block_id));
                        row.insert("kind".into(), json!(str_field(item, "kind")));
                        row.insert("raw".into(), json!(raw));
                        row.insert("label".into(), json!(str_field(item, "label")));
                        row.insert(
                            "targetPageId".into(),
                            json!(str_field(item, "targetPageId")),
                        );
                        row.insert("targetTitle".into(), json!(str_field(item, "targetTitle")));
                        row.insert("reason".into(), json!(str_field(item, "reason")));
                        row
                    })
                    .collect()
            })
            .unwrap_or_default();
        self.changed = true;
    }

    pub fn receive_dead_failed(&mut self, token: i64) {
        if token != self.dead_token {
            return;
        }
        self.dead_token = 0;
        self.changed = true;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tracks_outgoing_backlinks_dead_count_and_drops_stale_tokens() {
        let mut l = Links::new();
        assert!(!l.shown());
        assert_eq!(l.dead_count(), 0);

        let r1 = l.open("p1").0.expect("page request");
        assert!(l.shown());
        assert!(l.loading());

        let (r2, d2) = l.open("p2");
        let r2 = r2.expect("second page request");
        let d2 = d2.expect("dead request");
        let stale = json!({ "outgoing": [{ "blockId": "b0", "kind": "wikilink", "raw": "[[Old]]", "label": "Old", "targetPageId": "", "targetTitle": "Old", "dead": true, "reason": "missing" }], "backlinks": [] });
        l.receive_page(r1.token, stale.as_object().unwrap());
        assert!(l.loading());
        assert!(l.outgoing().is_empty());

        let fresh = json!({
            "outgoing": [{ "blockId": "b1", "kind": "wikilink", "raw": "[[Target]]", "label": "Target", "targetPageId": "p3", "targetTitle": "Target", "dead": false, "reason": "" }],
            "backlinks": [{ "sourcePageId": "p1", "sourceTitle": "Home", "blockId": "b2", "kind": "wikilink", "label": "P2", "snippet": "see [[P2]]" }]
        });
        l.receive_page(r2.token, fresh.as_object().unwrap());
        assert_eq!(l.outgoing().len(), 1);
        assert_eq!(l.backlinks().len(), 1);

        let dead_resp = json!({
            "deadLinks": [{ "sourcePageId": "p1", "sourceTitle": "Home", "blockId": "b9", "kind": "wikilink", "raw": "[[Gone]]", "label": "Gone", "targetPageId": "", "targetTitle": "Gone", "reason": "missing" }]
        });
        l.receive_dead(d2.token, dead_resp.as_object().unwrap());
        assert!(!l.loading());
        assert_eq!(l.dead_count(), 1);

        l.close();
        assert!(!l.shown());
        assert_eq!(l.dead_count(), 1);

        l.clear();
        assert_eq!(l.dead_count(), 0);
    }

    #[test]
    fn a_title_opens_its_oldest_live_page() {
        let page = |title: &str, created: &str, parent: &str, trashed: &str| {
            json!({ "title": title, "createdAt": created, "parentPageId": parent, "trashedAt": trashed })
                .as_object()
                .unwrap()
                .clone()
        };
        let mut pages = HashMap::from([
            (
                "bin".to_owned(),
                page("Bin", "2026-01-01", "", "2026-02-01"),
            ),
            // Older than every other Plan, but under a page in the trash.
            ("under".to_owned(), page("Plan", "2026-01-02", "bin", "")),
            ("c-tie".to_owned(), page("plan", "2026-01-03", "", "")),
            // Same age as "c-tie", so the id decides; the rest are younger.
            ("b-first".to_owned(), page("Plan", "2026-01-03", "", "")),
            ("blank".to_owned(), page("", "2026-01-09", "", "")),
        ]);
        for i in 0..20 {
            pages.insert(format!("a-{i}"), page(" PLAN ", "2026-01-04", "", ""));
        }

        assert_eq!(resolve(&pages, "", "Plan"), Target::Live("b-first".into()));
        assert_eq!(
            resolve(&pages, "", "untitled"),
            Target::Live("blank".into())
        );
        assert_eq!(resolve(&pages, "under", ""), Target::Trashed);
        assert_eq!(resolve(&pages, "", "Bin"), Target::Trashed);
        assert_eq!(resolve(&pages, "", "Gone"), Target::Missing);
    }

    #[test]
    fn opening_another_page_drops_the_last_pages_rows() {
        let mut l = Links::new();
        let r = l.open("p1").0.expect("page request");
        let resp = json!({ "outgoing": [{ "blockId": "b1", "raw": "[[A]]" }], "backlinks": [{ "sourcePageId": "p3" }] });
        l.receive_page(r.token, resp.as_object().unwrap());
        l.close();
        l.open("p2");
        assert!(l.outgoing().is_empty());
        assert!(l.backlinks().is_empty());
    }
}
