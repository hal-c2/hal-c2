//! Full-text search state for the open Space (`space.search`).
//!
//! Pure state machine matching `history.rs`: each query bumps a token so
//! out-of-order responses from earlier keystrokes are discarded. A refresh of the
//! same query while one is out waits for its reply, then asks once more.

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
    again: bool,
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
        self.again = false;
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
        if self.pending_token != 0 {
            self.again = true;
            return None;
        }
        self.set_query(&q)
    }

    /// Another Space is shown: the query stays, its results and any reply still out
    /// from the last Space do not.
    pub fn forget(&mut self) {
        self.results.clear();
        self.pending_token = 0;
        self.again = false;
        self.failed = false;
        self.changed = true;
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
        self.again = false;
        self.failed = false;
        self.changed = true;
    }

    /// Takes the results; returns the request a refresh asked for meanwhile.
    pub fn receive(&mut self, token: i64, response: &Entity) -> Option<Request> {
        if token != self.pending_token {
            return None;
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
        if std::mem::take(&mut self.again) {
            return self.refresh();
        }
        None
    }

    /// Whether the failed request was the one asked last.
    pub fn receive_failed(&mut self, token: i64) -> bool {
        if token != self.pending_token {
            return false;
        }
        self.pending_token = 0;
        self.again = false;
        self.failed = true;
        // An earlier query's results never show under a failed one.
        self.results.clear();
        self.changed = true;
        true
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

    fn hit(token: i64) -> Entity {
        json!({ "results": [{ "pageId": format!("p{token}"), "title": "Hit" }] })
            .as_object()
            .unwrap()
            .clone()
    }

    #[test]
    fn a_refresh_while_asking_waits_for_the_reply_then_asks_once_more() {
        let mut s = Search::new();
        let r1 = s.set_query("alpha").expect("first request");
        assert!(s.refresh().is_none());
        assert!(s.refresh().is_none());
        let again = s.receive(r1.token, &hit(r1.token)).expect("one more ask");
        assert_eq!(s.results().len(), 1);
        assert!(s.loading());
        assert!(s.receive(again.token, &hit(again.token)).is_none());
        assert!(!s.loading());
    }

    #[test]
    fn an_older_requests_failure_is_nobodys_news() {
        let mut s = Search::new();
        let r1 = s.set_query("alpha").expect("first request");
        let r2 = s.set_query("beta").expect("second request");
        assert!(!s.receive_failed(r1.token));
        assert!(!s.failed());
        assert!(s.receive_failed(r2.token));
    }

    #[test]
    fn another_space_keeps_the_query_and_drops_the_reply_still_out() {
        let mut s = Search::new();
        let r1 = s.set_query("alpha").expect("first request");
        s.receive(r1.token, &hit(r1.token));
        let r2 = s.refresh().expect("refresh");
        s.forget();
        assert!(s.results().is_empty());
        assert!(s.receive(r2.token, &hit(r2.token)).is_none());
        assert!(s.results().is_empty());
        assert_eq!(s.query(), "alpha");
        assert!(s.refresh().is_some());
    }

    #[derive(Clone, Debug)]
    enum Op {
        Set(usize),
        Refresh,
        Clear,
        Forget,
        Reply(usize, bool),
    }

    fn op() -> impl proptest::strategy::Strategy<Value = Op> {
        use proptest::prelude::*;
        prop_oneof![
            1 => (0..3usize).prop_map(Op::Set),
            3 => Just(Op::Refresh),
            1 => Just(Op::Clear),
            1 => Just(Op::Forget),
            3 => (0..4usize, proptest::bool::weighted(0.8)).prop_map(|(i, ok)| Op::Reply(i, ok)),
        ]
    }

    proptest::proptest! {
        /// Only a new query, a clear or another Space replaces a reply still out: a
        /// refresh meanwhile asks once more after it, so the reply always lands.
        #[test]
        fn a_refresh_never_discards_the_reply_it_waits_for(
            ops in proptest::collection::vec(op(), 1..40)
        ) {
            let mut s = Search::new();
            // (token, replaced) for every request still out.
            let mut out: Vec<(i64, bool)> = Vec::new();
            let mut wanted = false;
            let sent = |out: &mut Vec<(i64, bool)>, wanted: &mut bool, r: Option<Request>| {
                if let Some(r) = r {
                    out.push((r.token, false));
                    *wanted = false;
                }
            };
            let replace = |out: &mut Vec<(i64, bool)>| out.iter_mut().for_each(|o| o.1 = true);
            for op in ops {
                match op {
                    Op::Set(i) => {
                        replace(&mut out);
                        let r = s.set_query(["", "alpha", "beta"][i]);
                        sent(&mut out, &mut wanted, r);
                    }
                    Op::Refresh => {
                        let waiting = out.iter().any(|o| !o.1);
                        let r = s.refresh();
                        proptest::prop_assert!(!(waiting && r.is_some()));
                        if waiting {
                            wanted = true;
                        }
                        sent(&mut out, &mut wanted, r);
                    }
                    Op::Clear => {
                        replace(&mut out);
                        s.clear();
                    }
                    Op::Forget => {
                        replace(&mut out);
                        s.forget();
                    }
                    Op::Reply(i, ok) => {
                        if out.is_empty() {
                            continue;
                        }
                        let (token, replaced) = out.remove(i % out.len());
                        let before = s.results();
                        if ok {
                            let next = s.receive(token, &hit(token));
                            if replaced {
                                proptest::prop_assert!(next.is_none());
                                proptest::prop_assert_eq!(s.results(), before);
                            } else {
                                let page = s.results()[0].get("pageId").cloned();
                                proptest::prop_assert_eq!(page, Some(json!(format!("p{token}"))));
                                proptest::prop_assert_eq!(next.is_some(), wanted);
                                wanted = false;
                                sent(&mut out, &mut wanted, next);
                            }
                        } else {
                            proptest::prop_assert_eq!(s.receive_failed(token), !replaced);
                            if !replaced {
                                wanted = false;
                            }
                        }
                    }
                }
                proptest::prop_assert!(out.iter().filter(|o| !o.1).count() <= 1);
                proptest::prop_assert_eq!(s.loading(), out.iter().any(|o| !o.1));
            }
        }
    }
}
