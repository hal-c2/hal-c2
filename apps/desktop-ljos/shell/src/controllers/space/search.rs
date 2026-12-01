//! Full-text search state for the open Space (`space.search`).
//!
//! Pure state machine matching `history.rs`: each query bumps a token so
//! out-of-order responses from earlier keystrokes are discarded.

use serde_json::{Value, json};

use super::history::Request;
use super::rows::Row;
use super::stream::Entity;

fn str_field(obj: &Entity, key: &str) -> String {
    obj.get(key)
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned()
}

#[derive(Default)]
pub struct Search {
    query: String,
    results: Vec<Row>,
    tokens: i64,
    pending_token: i64,
    failed: bool,
    pub changed: bool,
}

impl Search {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn query(&self) -> &str {
        &self.query
    }

    pub fn active(&self) -> bool {
        !self.query.trim().is_empty()
    }

    pub fn loading(&self) -> bool {
        self.pending_token != 0
    }

    pub fn failed(&self) -> bool {
        self.failed
    }

    pub fn results(&self) -> Vec<Row> {
        self.results.clone()
    }

    /// Starts a search for `query`. Blank queries clear results with no RPC.
    pub fn set_query(&mut self, query: &str) -> Option<Request> {
        self.query = query.to_owned();
        self.failed = false;
        self.changed = true;
        let trimmed = query.trim();
        if trimmed.is_empty() {
            self.pending_token = 0;
            self.results.clear();
            return None;
        }
        self.tokens += 1;
        self.pending_token = self.tokens;
        Some(Request {
            token: self.pending_token,
            payload: json!({ "query": trimmed, "limit": 30 }),
        })
    }

    pub fn refresh(&mut self) -> Option<Request> {
        let q = self.query.clone();
        if q.trim().is_empty() {
            return None;
        }
        self.set_query(&q)
    }

    pub fn clear(&mut self) {
        if self.query.is_empty()
            && self.results.is_empty()
            && self.pending_token == 0
            && !self.failed
        {
            return;
        }
        self.query.clear();
        self.results.clear();
        self.pending_token = 0;
        self.failed = false;
        self.changed = true;
    }

    pub fn receive(&mut self, token: i64, response: &Entity) {
        if token != self.pending_token {
            return;
        }
        self.pending_token = 0;
        self.failed = false;
        self.results = response
            .get("results")
            .and_then(Value::as_array)
            .map(|items| {
                items
                    .iter()
                    .filter_map(Value::as_object)
                    .map(|item| {
                        let page_id = str_field(item, "pageId");
                        let mut row = Row::new();
                        row.insert("id".into(), json!(page_id));
                        row.insert("pageId".into(), json!(page_id));
                        row.insert("title".into(), json!(str_field(item, "title")));
                        row.insert("snippet".into(), json!(str_field(item, "snippet")));
                        row.insert("matchedIn".into(), json!(str_field(item, "matchedIn")));
                        row.insert("blockId".into(), json!(str_field(item, "blockId")));
                        row
                    })
                    .collect()
            })
            .unwrap_or_default();
        self.changed = true;
    }

    pub fn receive_failed(&mut self, token: i64) {
        if token != self.pending_token {
            return;
        }
        self.pending_token = 0;
        self.failed = true;
        // An earlier query's results never show under a failed one.
        self.results.clear();
        self.changed = true;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn discards_stale_search_replies_and_clears_blank_queries() {
        let mut s = Search::new();
        assert!(!s.active());
        assert!(s.set_query("   ").is_none());
        assert!(!s.active());

        let r1 = s.set_query("alpha").expect("first request");
        assert!(s.active());
        assert!(s.loading());

        let r2 = s.set_query("beta").expect("second request");
        assert_ne!(r1.token, r2.token);

        let stale = json!({
            "results": [{ "pageId": "p1", "title": "Alpha", "snippet": "old", "matchedIn": "title", "blockId": "" }]
        });
        s.receive(r1.token, stale.as_object().unwrap());
        assert!(s.loading());
        assert!(s.results().is_empty());

        let fresh = json!({
            "results": [{ "pageId": "p2", "title": "Beta", "snippet": "new", "matchedIn": "body", "blockId": "b1" }]
        });
        s.receive(r2.token, fresh.as_object().unwrap());
        assert!(!s.loading());
        assert_eq!(s.results().len(), 1);
        assert_eq!(
            s.results()[0].get("pageId").and_then(Value::as_str),
            Some("p2")
        );

        s.clear();
        assert!(!s.active());
        assert!(s.results().is_empty());
    }

    #[test]
    fn a_failed_search_drops_the_last_querys_results() {
        let mut s = Search::new();
        let r1 = s.set_query("alpha").expect("first request");
        let resp = json!({ "results": [{ "pageId": "p1", "title": "Alpha" }] });
        s.receive(r1.token, resp.as_object().unwrap());
        let r2 = s.set_query("beta").expect("second request");
        assert_eq!(s.results().len(), 1);
        s.receive_failed(r2.token);
        assert!(s.failed());
        assert!(s.results().is_empty());
    }
}
