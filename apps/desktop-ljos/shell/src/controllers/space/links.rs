//! Page links (outgoing + backlinks) and Space-wide dead links state
//! (`space.page.links`, `space.links.dead`).
//!
//! Pure state machine matching `history.rs`: tracks independent stale tokens
//! for page-level links and Space-wide dead links. A refresh while a request is
//! out waits for its reply and then asks once more, so a slow MC still answers
//! instead of every tick discarding the reply before it lands.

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
    page_again: bool,
    dead_again: bool,
    failed: bool,
    dead_failed: bool,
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

    /// The page's links, or the Space's dead links, could not be read. A dead-link
    /// failure stays until dead links are read again, whatever the page's links do.
    pub fn failed(&self) -> bool {
        self.failed || self.dead_failed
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

    /// Asks again about the shown page, or after the reply still out.
    pub fn refresh_page(&mut self) -> Option<Request> {
        if !self.shown {
            return None;
        }
        if self.page_token != 0 {
            self.page_again = true;
            return None;
        }
        self.request_page()
    }

    /// Asks again for the Space's dead links, or after the reply still out.
    pub fn refresh_dead(&mut self) -> Option<Request> {
        if self.dead_token != 0 {
            self.dead_again = true;
            return None;
        }
        self.tokens += 1;
        self.dead_token = self.tokens;
        self.changed = true;
        Some(Request {
            token: self.dead_token,
            payload: json!({}),
        })
    }

    /// Another Space is shown: nothing read from the last one, nor a reply still out
    /// from it, shows under this one.
    pub fn forget(&mut self) {
        self.outgoing.clear();
        self.backlinks.clear();
        self.dead_links.clear();
        self.page_token = 0;
        self.dead_token = 0;
        self.page_again = false;
        self.dead_again = false;
        self.failed = false;
        self.dead_failed = false;
        self.changed = true;
    }

    fn request_page(&mut self) -> Option<Request> {
        self.page_again = false;
        // Asking again is not failing: the old failure goes with the new question.
        self.failed = false;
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
        self.page_again = false;
        self.failed = false;
        self.changed = true;
    }

    pub fn clear(&mut self) {
        self.shown = false;
        self.page_id.clear();
        self.forget();
    }

    /// Takes the page's links; returns the request a refresh asked for meanwhile.
    pub fn receive_page(&mut self, token: i64, response: &Entity) -> Option<Request> {
        if token != self.page_token {
            return None;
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
        if self.page_again {
            return self.request_page();
        }
        None
    }

    /// Whether the failed request was the one asked last: an older one's failure is
    /// nobody's news.
    pub fn receive_page_failed(&mut self, token: i64) -> bool {
        if token != self.page_token {
            return false;
        }
        self.page_token = 0;
        self.page_again = false;
        self.failed = true;
        self.changed = true;
        true
    }

    /// Takes the Space's dead links; returns the request a refresh asked for meanwhile.
    pub fn receive_dead(&mut self, token: i64, response: &Entity) -> Option<Request> {
        if token != self.dead_token {
            return None;
        }
        self.dead_token = 0;
        self.dead_failed = false;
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
        if std::mem::take(&mut self.dead_again) {
            return self.refresh_dead();
        }
        None
    }

    /// Whether the failed request was the one asked last.
    pub fn receive_dead_failed(&mut self, token: i64) -> bool {
        if token != self.dead_token {
            return false;
        }
        self.dead_token = 0;
        self.dead_again = false;
        self.dead_failed = true;
        self.changed = true;
        true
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

        let (r1, d1) = l.open("p1");
        let r1 = r1.expect("page request");
        let d1 = d1.expect("dead request");
        assert!(l.shown());
        assert!(l.loading());

        let (r2, d2) = l.open("p2");
        let r2 = r2.expect("second page request");
        // The dead links are the Space's: the second open asks again once the first answers.
        assert!(d2.is_none());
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
        let d3 = l
            .receive_dead(d1.token, dead_resp.as_object().unwrap())
            .expect("dead request asked meanwhile");
        assert_eq!(l.dead_count(), 1);
        assert!(l.loading());
        assert!(
            l.receive_dead(d3.token, dead_resp.as_object().unwrap())
                .is_none()
        );
        assert!(!l.loading());
        assert_eq!(l.dead_count(), 1);

        l.close();
        assert!(!l.shown());
        assert_eq!(l.dead_count(), 1);

        l.clear();
        assert_eq!(l.dead_count(), 0);
    }

    fn links_reply() -> Entity {
        json!({ "outgoing": [], "backlinks": [] })
            .as_object()
            .unwrap()
            .clone()
    }

    fn dead_reply(n: usize) -> Entity {
        let dead: Vec<Value> = (0..n)
            .map(|i| json!({ "sourcePageId": "p1", "blockId": format!("b{i}"), "raw": "[[Gone]]" }))
            .collect();
        json!({ "deadLinks": dead }).as_object().unwrap().clone()
    }

    #[test]
    fn a_dead_link_failure_shows_until_dead_links_are_read() {
        let mut l = Links::new();
        let (page, dead) = l.open("p1");
        assert!(l.receive_dead_failed(dead.unwrap().token));
        l.receive_page(page.unwrap().token, &links_reply());
        assert!(l.failed());
        let dead = l.refresh_dead().expect("dead links again");
        l.receive_dead(dead.token, &dead_reply(1));
        assert!(!l.failed());
        assert_eq!(l.dead_count(), 1);
    }

    #[test]
    fn a_refresh_while_asking_waits_for_the_reply_then_asks_once_more() {
        let mut l = Links::new();
        let (page, dead) = l.open("p1");
        let (page, dead) = (page.unwrap(), dead.unwrap());
        assert!(l.refresh_page().is_none());
        assert!(l.refresh_dead().is_none());
        let page_again = l
            .receive_page(page.token, &links_reply())
            .expect("page again");
        let dead_again = l
            .receive_dead(dead.token, &dead_reply(2))
            .expect("dead again");
        assert_eq!(l.dead_count(), 2);
        assert!(l.receive_page(page_again.token, &links_reply()).is_none());
        assert!(l.receive_dead(dead_again.token, &dead_reply(0)).is_none());
        assert!(!l.loading());
        assert_eq!(l.dead_count(), 0);
    }

    #[test]
    fn an_older_requests_failure_is_nobodys_news() {
        let mut l = Links::new();
        let first = l.open("p1").0.unwrap();
        let second = l.select_page("p2");
        let second = second.unwrap();
        assert!(!l.receive_page_failed(first.token));
        assert!(!l.failed());
        assert!(l.receive_page_failed(second.token));
        assert!(l.failed());
    }

    #[test]
    fn another_space_drops_what_the_last_one_said() {
        let mut l = Links::new();
        let dead = l.refresh_dead().unwrap();
        l.receive_dead(dead.token, &dead_reply(3));
        let (page, dead) = l.open("p1");
        l.forget();
        assert_eq!(l.dead_count(), 0);
        assert!(
            l.receive_dead(dead.unwrap().token, &dead_reply(1))
                .is_none()
        );
        assert!(
            l.receive_page(page.unwrap().token, &links_reply())
                .is_none()
        );
        assert_eq!(l.dead_count(), 0);
        assert!(l.shown());
        assert!(l.refresh_dead().is_some());
        assert!(l.refresh_page().is_some());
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
    fn a_page_under_a_trashed_ancestor_resolves_as_trashed_by_title_and_id() {
        let page = |title: &str, created: &str, parent: &str, trashed: &str| {
            json!({ "title": title, "createdAt": created, "parentPageId": parent, "trashedAt": trashed })
                .as_object()
                .unwrap()
                .clone()
        };
        let pages = HashMap::from([
            (
                "root".to_owned(),
                page("Root", "2026-01-01", "", "2026-02-01"),
            ),
            ("mid".to_owned(), page("Mid", "2026-01-02", "root", "")),
            ("leaf".to_owned(), page("Leaf", "2026-01-03", "mid", "")),
            (
                "cyc-a".to_owned(),
                page("CycleA", "2026-01-04", "cyc-b", ""),
            ),
            (
                "cyc-b".to_owned(),
                page("CycleB", "2026-01-05", "cyc-a", ""),
            ),
        ]);

        assert_eq!(resolve(&pages, "leaf", ""), Target::Trashed);
        assert_eq!(resolve(&pages, "", "Leaf"), Target::Trashed);
        assert_eq!(resolve(&pages, "mid", "Mid"), Target::Trashed);
        assert_eq!(resolve(&pages, "", "CycleA"), Target::Live("cyc-a".into()));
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
