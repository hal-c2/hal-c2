//! ThreadPreviews' core: tst_TimelinePreviewsRegression's cases, the
//! preview scenarios' suggestions, and tst_TimelinePreviewsProp's state
//! machine against a simulated MC.

use std::collections::HashSet;

use ljos::prelude::Value;
use proptest::prelude::*;
use serde_json::json;

use super::super::rows::{Mirror, RowChange, RowSource};
use super::{Effect, Json, MAX_RECENTS, PreviewNote, Previews, Then, shown, web_address};
use crate::thread_view::preview_history::{PreviewHistory, TIMED_SINCE};

const ENVIRONMENT: &str = "env-a";
const MC: &str = "mc-a";
const THREAD: &str = "t1";

fn tab(id: &str) -> Json {
    tab_at(id, json!({"_tag": "Idle"}))
}

fn tab_at(id: &str, nav: Json) -> Json {
    json!({"threadId": THREAD, "tabId": id, "navStatus": nav})
}

fn list(sessions: Vec<Json>, revision: i64, epoch: &str) -> Json {
    json!({"sessions": sessions, "serverEpoch": epoch, "revision": revision})
}

fn event(kind: &str, tab: &str, revision: i64, mut fields: Json) -> Json {
    let object = fields.as_object_mut().unwrap();
    object.insert("type".into(), json!(kind));
    object.insert("threadId".into(), json!(THREAD));
    object.insert("tabId".into(), json!(tab));
    object.insert("serverEpoch".into(), json!("epoch-1"));
    object.insert("revision".into(), json!(revision));
    fields
}

fn tab_ids(previews: &Previews) -> Vec<String> {
    (0..previews.row_count())
        .map(|r| match previews.data(r, "tabId") {
            Value::String(a) => a.to_string(),
            _ => String::new(),
        })
        .collect()
}

/// The calls the previews made, held: (method, then).
fn calls(previews: &mut Previews) -> Vec<(&'static str, Then)> {
    previews
        .take_effects()
        .into_iter()
        .filter_map(|effect| match effect {
            Effect::Call { method, then, .. } => Some((method, then)),
            _ => None,
        })
        .collect()
}

fn held(previews: &mut Previews, method: &str) -> Then {
    calls(previews)
        .into_iter()
        .find(|(m, _)| *m == method)
        .map(|(_, then)| then)
        .unwrap_or_else(|| panic!("{method} was asked"))
}

/// Shown and listing: the list call is held.
fn show() -> (Previews, Then) {
    let mut previews = Previews::new();
    previews.set_thread(ENVIRONMENT, THREAD, MC);
    previews.set_active(true);
    let effects = previews.take_effects();
    assert_eq!(
        effects[..2],
        [
            Effect::FollowServers(MC.to_owned()),
            Effect::Follow(MC.to_owned())
        ]
    );
    let list = effects
        .into_iter()
        .find_map(|e| match e {
            Effect::Call {
                method: "preview.list",
                then,
                ..
            } => Some(then),
            _ => None,
        })
        .expect("the list is asked for");
    (previews, list)
}

fn resets(previews: &mut Previews) -> usize {
    previews
        .take_changes()
        .iter()
        .filter(|c| matches!(c, RowChange::Reset(_)))
        .count()
}

// A tab closed while the first list was on its way came back with that
// list, which was read before the close: events before the list were
// dropped. Nor does the list show it for a moment, resetting the rows for
// nothing.
#[test]
fn a_tab_closed_while_the_list_is_on_its_way_stays_closed() {
    let (mut p, list_call) = show();
    p.take_changes();
    p.on_event(&event("closed", "tab-1", 2, json!({})));
    p.answer(list_call, Ok(list(vec![tab("tab-1")], 1, "epoch-1")));
    assert_eq!(p.status(), "ready");
    assert!(tab_ids(&p).is_empty());
    assert_eq!(resets(&mut p), 0);
}

// An MC that restarted while the client was away kept showing the tabs it
// no longer has: nothing asked for the list again on the reconnect.
#[test]
fn a_reconnect_lists_the_tabs_again() {
    let (mut p, list_call) = show();
    p.answer(list_call, Ok(list(vec![tab("tab-1")], 1, "epoch-1")));
    assert_eq!(tab_ids(&p), ["tab-1"]);
    p.ready_changed(false);
    p.ready_changed(true);
    let again = held(&mut p, "preview.list");
    p.answer(again, Ok(list(vec![], 0, "epoch-2")));
    assert!(tab_ids(&p).is_empty());
}

// A list read before an event the client had already applied was dropped
// whole, so a tab closed while nobody watched stayed shown.
#[test]
fn a_list_older_than_an_event_still_drops_what_it_closed() {
    let (mut p, list_call) = show();
    p.answer(list_call, Ok(list(vec![tab("tab-1")], 1, "epoch-1")));
    p.set_active(false);
    // The MC closes tab-1 (revision 2) unwatched, then lists, then opens
    // tab-2.
    p.set_active(true);
    let again = held(&mut p, "preview.list");
    p.on_event(&event(
        "opened",
        "tab-2",
        3,
        json!({"snapshot": tab("tab-2")}),
    ));
    p.answer(again, Ok(list(vec![], 2, "epoch-1")));
    assert_eq!(tab_ids(&p), ["tab-2"]);
}

// A close the MC refused after the list was read again did not put the tab
// back: the reload made its answer look like one for another thread.
#[test]
fn a_refused_close_after_a_reload_puts_the_tab_back() {
    let (mut p, list_call) = show();
    p.answer(list_call, Ok(list(vec![tab("tab-1")], 1, "epoch-1")));
    p.close("tab-1");
    let close = held(&mut p, "preview.close");
    p.reload();
    let again = held(&mut p, "preview.list");
    p.answer(again, Ok(list(vec![tab("tab-1")], 1, "epoch-1")));
    assert!(tab_ids(&p).is_empty());
    p.answer(close, Err("no".into()));
    assert_eq!(tab_ids(&p), ["tab-1"]);
    let effects = p.take_effects();
    assert!(effects.contains(&Effect::Notify {
        title: "Could not close the browser tab",
        description: "no".into()
    }));
}

// A tab whose page failed while its close was on the way came back, when the
// MC refused the close, as it was before: its events were dropped.
#[test]
fn a_refused_close_brings_the_tab_back_as_it_is_now() {
    let (mut p, list_call) = show();
    p.answer(list_call, Ok(list(vec![tab("tab-1")], 1, "epoch-1")));
    p.close("tab-1");
    let close = held(&mut p, "preview.close");
    p.on_event(&event(
        "failed",
        "tab-1",
        2,
        json!({"url": "", "description": "refused"}),
    ));
    assert!(tab_ids(&p).is_empty());
    p.answer(close, Err("no".into()));
    assert_eq!(tab_ids(&p), ["tab-1"]);
    assert_eq!(p.data(0, "status"), Value::from("failed"));
}

// A tab the MC closed while the client's close was on the way came back when
// that close was refused.
#[test]
fn a_refused_close_of_a_tab_the_mc_closed_stays_closed() {
    let (mut p, list_call) = show();
    p.answer(list_call, Ok(list(vec![tab("tab-1")], 1, "epoch-1")));
    p.close("tab-1");
    let close = held(&mut p, "preview.close");
    p.on_event(&event("closed", "tab-1", 2, json!({})));
    p.answer(close, Err("no".into()));
    assert!(tab_ids(&p).is_empty());
}

// A tab whose snapshot changed only where no row reads it repainted, and a
// list with such a change reset every row.
#[test]
fn a_change_no_role_shows_repaints_nothing() {
    let (mut p, list_call) = show();
    let loaded = json!({"_tag": "Success", "url": "http://localhost:3000/"});
    p.answer(
        list_call,
        Ok(list(vec![tab_at("tab-1", loaded.clone())], 1, "epoch-1")),
    );
    p.take_changes();
    let mut titled = loaded.clone();
    titled["title"] = json!("");
    p.on_event(&event(
        "navigated",
        "tab-1",
        2,
        json!({"snapshot": tab_at("tab-1", titled)}),
    ));
    p.reload();
    let again = held(&mut p, "preview.list");
    let mut later = tab_at("tab-1", loaded);
    later["createdAt"] = json!("2026-09-23T10:00:00Z");
    p.answer(again, Ok(list(vec![later], 2, "epoch-1")));
    assert_eq!(p.take_changes(), []);
}

#[test]
fn a_failed_page_says_why() {
    let (mut p, list_call) = show();
    p.answer(list_call, Ok(list(vec![tab("tab-1")], 1, "epoch-1")));
    p.on_event(&event(
        "failed",
        "tab-1",
        2,
        json!({"url": "http://localhost:9/", "description": "refused"}),
    ));
    assert_eq!(p.data(0, "status"), Value::from("failed"));
    assert_eq!(p.data(0, "problem"), Value::from("refused"));
    assert_eq!(p.data(0, "title"), Value::from("http://localhost:9/"));
    let quiet = tab_at("t", json!({"_tag": "LoadFailed"}));
    assert_eq!(shown(&quiet, "problem"), "The page did not load.");
    assert_eq!(shown(&tab("t"), "title"), "New tab");
}

// The tab suggests the running servers, configured preview addresses and up
// to 10 recent pages, each address once.
#[test]
fn a_new_tab_suggests_servers_configured_pages_and_recent_ones() {
    let mut p = Previews::new();
    p.servers_listed(vec![
        json!({"url": "http://localhost:5173/", "processName": "vite"}),
    ]);
    p.set_configured(vec![
        "http://localhost:5173/".into(),
        "http://localhost:4000/".into(),
    ]);
    let mut history = PreviewHistory::default();
    for n in 0..12 {
        let url = format!("http://localhost:{}/", 7000 + n);
        history.visit("env:p", &url, "", TIMED_SINCE + n);
    }
    // One already offered, by another anchor.
    history.visit(
        "env:p",
        "http://localhost:4000/#top",
        "Docs",
        TIMED_SINCE + 20,
    );
    p.set_history(Some(history));
    p.set_project("env:p");
    let suggestions = p.suggestions();
    assert_eq!(suggestions.len(), 2 + MAX_RECENTS - 1);
    assert_eq!(
        suggestions[0],
        json!({
            "url": "http://localhost:5173/", "label": "vite", "kind": "server",
            "title": "vite", "detail": "localhost:5173",
        })
    );
    assert_eq!(suggestions[1]["kind"], "configured");
    assert_eq!(suggestions[1]["title"], "localhost:4000");
    assert_eq!(suggestions[2]["kind"], "recent");
    assert_eq!(suggestions[2]["url"], "http://localhost:7011");
    assert_eq!(suggestions[2]["visitedAt"], TIMED_SINCE + 11);
    assert_eq!(p.take_notes(), vec![PreviewNote::Suggestions; 4]);
}

#[test]
fn navigating_remembers_the_page_and_opens_it() {
    let (mut p, list_call) = show();
    p.answer(list_call, Ok(list(vec![tab("tab-1")], 1, "epoch-1")));
    assert_eq!(p.empty_tab(), "tab-1");
    p.set_history(Some(PreviewHistory::default()));
    p.set_project("env:p");
    p.navigate("tab-1", "  localhost:3000 ");
    let then = held(&mut p, "preview.navigate");
    assert!(matches!(&then, Then::Navigate { url, .. } if url == "http://localhost:3000/"));
    let mut snapshot = tab_at(
        "tab-1",
        json!({"_tag": "Success", "url": "http://localhost:3000/"}),
    );
    snapshot["updatedAt"] = json!("2026-09-23T09:00:00.000Z");
    p.answer(then, Ok(snapshot));
    assert_eq!(p.empty_tab(), "");
    let mut kept = PreviewHistory::default();
    kept.visit("env:p", "http://localhost:3000/", "", 1_790_154_000_000);
    assert_eq!(
        p.take_effects(),
        [
            Effect::KeepHistory(kept.to_json()),
            Effect::Open("http://localhost:3000/".into()),
        ]
    );
    p.navigate("tab-1", "ftp://x");
    assert!(matches!(&p.take_effects()[..], [Effect::Notify { .. }]));
}

/// Shown, thread t2 on the cluster's other MC (env-b), listed with `tabs`.
fn remote_shown(tabs: Vec<Json>) -> Previews {
    let mut p = Previews::new();
    p.set_connection(ENVIRONMENT, true);
    p.set_thread("env-b", "t2", "mc-b");
    p.set_active(true);
    let list_call = held(&mut p, "preview.list");
    p.answer(list_call, Ok(list(tabs, 1, "epoch-1")));
    p
}

fn remote_tab(id: &str, url: &str) -> Json {
    json!({"threadId": "t2", "tabId": id, "navStatus": {"_tag": "Success", "url": url}})
}

/// The one call the previews made: (environment, method, payload, then).
fn only_call(p: &mut Previews) -> (String, &'static str, Json, Then) {
    let effects = p.take_effects();
    match &effects[..] {
        [
            Effect::Call {
                environment,
                method,
                payload,
                then,
            },
        ] => (environment.clone(), method, payload.clone(), then.clone()),
        _ => panic!("one call, not {effects:?}"),
    }
}

#[test]
fn a_dev_server_on_another_mc_opens_through_the_connected_mcs_forward() {
    let mut p = remote_shown(vec![remote_tab("tab-1", "http://localhost:5173/")]);
    // A tab names the port: the connected MC forwards it at once, the
    // address kept but for its port, and 127.0.0.1 for an address by number.
    p.open_address("http://127.0.0.1:5173/app?q=1#top");
    let (environment, method, payload, then) = only_call(&mut p);
    assert_eq!(
        (environment.as_str(), method),
        (ENVIRONMENT, "preview.forward")
    );
    assert_eq!(
        payload,
        json!({"environmentId": "env-b", "threadId": "t2", "port": 5173})
    );
    p.answer(then, Ok(json!({"port": 15173})));
    assert_eq!(
        p.take_effects(),
        [Effect::Open("http://127.0.0.1:15173/app?q=1#top".into())]
    );
    // The tab's own page, the same way.
    p.open("tab-1");
    let (_, method, _, then) = only_call(&mut p);
    assert_eq!(method, "preview.forward");
    p.answer(then, Ok(json!({"port": 15173})));
    assert_eq!(
        p.take_effects(),
        [Effect::Open("http://localhost:15173/".into())]
    );
    // No tab names the port: the thread's MC opens one for it first.
    p.open_address("http://[::1]:3000/");
    let (environment, method, payload, then) = only_call(&mut p);
    assert_eq!((environment.as_str(), method), ("env-b", "preview.open"));
    assert_eq!(
        payload,
        json!({"threadId": "t2", "url": "http://[::1]:3000/"})
    );
    p.answer(then, Ok(remote_tab("tab-2", "http://[::1]:3000/")));
    assert_eq!(tab_ids(&p), ["tab-1", "tab-2"]);
    let (_, method, _, then) = only_call(&mut p);
    assert_eq!(method, "preview.forward");
    // A forward that answers no port of its own is at the same one.
    p.answer(then, Ok(json!({})));
    assert_eq!(
        p.take_effects(),
        [Effect::Open("http://127.0.0.1:3000/".into())]
    );
    // A refused forward says why.
    p.open_address("http://localhost:5173/");
    let (_, _, _, then) = only_call(&mut p);
    p.answer(then, Err("no grant".into()));
    assert_eq!(
        p.take_effects(),
        [Effect::Notify {
            title: "Could not open the page",
            description: "no grant".into()
        }]
    );
}

#[test]
fn a_link_while_the_tabs_are_hidden_asks_the_mc_which_there_are() {
    let mut p = Previews::new();
    p.set_connection(ENVIRONMENT, true);
    p.set_thread("env-b", "t2", "mc-b");
    p.open_address("http://localhost:5173/");
    let (environment, method, _, then) = only_call(&mut p);
    assert_eq!((environment.as_str(), method), ("env-b", "preview.list"));
    let tabs = vec![remote_tab("tab-1", "http://localhost:5173/")];
    p.answer(then, Ok(list(tabs, 1, "epoch-1")));
    let (_, method, _, _) = only_call(&mut p);
    assert_eq!(method, "preview.forward");
    // Hidden, the list adds no rows.
    assert!(tab_ids(&p).is_empty());
}

#[test]
fn other_addresses_open_as_they_are() {
    let opened = |p: &mut Previews, url: &str| {
        p.open_address(url);
        assert_eq!(p.take_effects(), [Effect::Open(url.to_owned())], "{url}");
    };
    // Not a dev server's loopback address.
    let mut p = remote_shown(vec![]);
    opened(&mut p, "https://example.com/");
    opened(&mut p, "http://192.168.1.20:3000/");
    opened(&mut p, "localhost:3000");
    // A connected MC on another machine: its forward would listen there.
    p.set_connection(ENVIRONMENT, false);
    opened(&mut p, "http://localhost:3000/");
    // A thread on the connected MC.
    let (mut p, list_call) = show();
    p.set_connection(ENVIRONMENT, true);
    p.answer(list_call, Ok(list(vec![], 1, "epoch-1")));
    opened(&mut p, "http://localhost:3000/");
    // A thread on no MC the cluster knows.
    let mut p = Previews::new();
    p.set_connection(ENVIRONMENT, true);
    p.set_thread("env-b", "t2", "");
    opened(&mut p, "http://localhost:3000/");
}

// Embedded, a page on this machine opens in a tab of the panel; one the MC
// opened after the panel stopped showing tabs asked to be shown anyway (the
// property found it).
#[test]
fn a_page_opened_in_a_tab_shows_only_while_the_panel_shows_tabs() {
    let (mut p, list_call) = show();
    p.set_embedded(true);
    p.answer(list_call, Ok(list(vec![], 1, "epoch-1")));
    p.take_effects();
    p.take_notes();
    p.open_address("http://localhost:3000/");
    let open = held(&mut p, "preview.open");
    p.answer(
        open,
        Ok(tab_at("tab-1", json!({"url": "http://localhost:3000/"}))),
    );
    assert!(p.take_notes().contains(&PreviewNote::Show("tab-1".into())));
    p.open_address("http://localhost:4000/");
    let open = held(&mut p, "preview.open");
    p.set_embedded(false);
    p.take_notes();
    p.answer(
        open,
        Ok(tab_at("tab-2", json!({"url": "http://localhost:4000/"}))),
    );
    let notes = p.take_notes();
    assert!(
        !notes
            .iter()
            .any(|note| matches!(note, PreviewNote::Show(_))),
        "{notes:?}"
    );
}

// A link opened for a thread on another MC gets a tab there first; when the
// answers came after the user had gone to another thread, that tab showed
// in the other thread's list.
#[test]
fn a_link_for_a_thread_left_behind_adds_no_tab_to_the_next_one() {
    let mut p = Previews::new();
    p.set_connection(ENVIRONMENT, true);
    p.set_thread("env-b", "t2", "mc-b");
    p.open_address("http://localhost:3000/");
    let remote_list = held(&mut p, "preview.list");
    p.set_thread(ENVIRONMENT, THREAD, MC);
    p.set_active(true);
    let list_call = held(&mut p, "preview.list");
    p.answer(list_call, Ok(list(vec![], 1, "epoch-1")));
    p.answer(remote_list, Ok(list(vec![], 1, "epoch-1")));
    let open = held(&mut p, "preview.open");
    let opened = json!({"threadId": "t2", "tabId": "tab-9", "navStatus": {"_tag": "Loading", "url": "http://localhost:3000/"}});
    p.answer(open, Ok(opened));
    assert!(tab_ids(&p).is_empty());
}

#[test]
fn web_addresses_are_read_as_a_browser_would() {
    assert_eq!(
        web_address("example.com").as_deref(),
        Some("http://example.com/")
    );
    assert_eq!(
        web_address("https://a.test/x").as_deref(),
        Some("https://a.test/x")
    );
    assert_eq!(web_address("/tmp/x"), None);
    assert_eq!(web_address("   "), None);
    assert_eq!(web_address("mailto:a@b.c"), None);
}

// tst_TimelinePreviewsProp: a thread's browser tabs against a simulated MC
// that keeps every thread's tabs, changes them and says so with `preview`
// events, and holds each answer until a step answers it, in any order, or
// refuses it. A list is read when the MC takes the call up, when it is
// asked for or any time before it answers: one answered late is older than
// the events sent since, one read late newer than events the client already
// has. The user switches threads, hides and shows the tab, reloads, closes
// tabs and opens new ones; the MC can restart. t2 lives on another MC of the
// cluster, so a link the user opens for it (open_address) goes through a tab
// of its and the connected MC's forward (`preview.forward`, held too),
// unless the connected MC is on another machine.
//
// After each step the rows are all of the thread shown, each once, and the
// row signals keep a view in step; a row that stayed the same is not
// redrawn, and nothing resets for no change. Once every answer is in, a
// shown list that loaded is the MC's tabs of the thread. Every page the
// browser opens is a link the user opened, at its address or at the forward
// of a port the thread's MC granted; once every answer is in, each link has
// opened or said why not.

const REMOTE: &str = "env-b";
const REMOTE_MC: &str = "mc-b";
const LINKS: &[&str] = &[
    "http://localhost:3000/",
    "http://127.0.0.1:5173/app?q=1#top",
    "http://[::1]:3000/",
    "https://example.com/",
];

/// t2 is on the cluster's other MC.
fn environment_of(thread: &str) -> &'static str {
    if thread == "t2" { REMOTE } else { ENVIRONMENT }
}

fn mc_of(thread: &str) -> &'static str {
    if thread == "t2" { REMOTE_MC } else { MC }
}

fn sim_port_of(url: &url::Url) -> u16 {
    url.port()
        .unwrap_or(if url.scheme() == "https" { 443 } else { 80 })
}

fn sim_loopback(url: &url::Url) -> bool {
    match url.host() {
        Some(url::Host::Domain(host)) => host == "localhost",
        Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
        Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
        None => false,
    }
}

/// Where the connected MC forwards a port: elsewhere, as when the port is
/// taken here.
fn forward_port_of(port: u16) -> u16 {
    port + 10000
}

/// A link the user opened for a thread, not yet in the browser. One that
/// `forwards` was a loopback address of a thread on another MC while the
/// connected MC was here: it waits on the MC, and opens as it is only if the
/// connected MC is no longer here once the last answer comes. Any other
/// opens as it is at once.
struct Link {
    thread: String,
    url: String,
    forwards: bool,
}

const THREADS: &[&str] = &["t1", "t2"];
const TABS: &[&str] = &["tab-1", "tab-2", "tab-3", "tab-4"];
const URLS: &[&str] = &["", "http://localhost:3000/", "http://localhost:5173/"];
const MAX_TABS: usize = 6;

/// A call the MC holds, and for a list what it read when asked.
struct Held {
    environment: String,
    method: &'static str,
    payload: Json,
    then: Then,
    list: Json,
}

struct Sim {
    previews: Previews,
    mirror: Mirror,
    following: bool,
    tabs: Vec<Json>,
    thread_of: std::collections::HashMap<String, String>,
    epoch: u32,
    revision: i64,
    opened: u32,
    held: Vec<Held>,
    // What the user chose: the thread shown and whether the tab is.
    thread: String,
    active: bool,
    /// Whether the connected MC is on this machine.
    here: bool,
    links: Vec<Link>,
    /// The forwards granted: (thread, port).
    granted: Vec<(String, u16)>,
    /// Links that said why they did not open; calls sent to an MC other
    /// than the thread's (or a forward to one other than the connected
    /// one); pages opened for no link.
    link_errors: usize,
    misrouted: Vec<String>,
    stray: Vec<String>,
    /// The panel shows tabs itself (desktop's browser tabs), and an empty
    /// tab or the overview offers the servers.
    embedded: bool,
    suggesting: bool,
    following_servers: bool,
    /// In-tab opens (embedded) the MC refused: each says why.
    shows_failed: usize,
}

impl Sim {
    fn new() -> Sim {
        let mut previews = Previews::new();
        previews.set_connection(ENVIRONMENT, true);
        let mirror = Mirror::of(&mut previews);
        Sim {
            previews,
            mirror,
            following: false,
            tabs: Vec::new(),
            thread_of: std::collections::HashMap::new(),
            epoch: 1,
            revision: 0,
            opened: 0,
            held: Vec::new(),
            thread: String::new(),
            active: false,
            here: true,
            links: Vec::new(),
            granted: Vec::new(),
            link_errors: 0,
            misrouted: Vec::new(),
            stray: Vec::new(),
            embedded: false,
            suggesting: false,
            following_servers: false,
            shows_failed: 0,
        }
    }

    fn epoch(&self) -> String {
        format!("epoch-{}", self.epoch)
    }

    /// Runs what the previews asked for: subscriptions, and calls the MC
    /// reads (a list, when asked) and holds.
    fn pump(&mut self) {
        loop {
            let effects = self.previews.take_effects();
            if effects.is_empty() {
                return;
            }
            for effect in effects {
                match effect {
                    Effect::Follow(mc) => {
                        assert_eq!(mc, mc_of(&self.thread));
                        self.following = true;
                    }
                    Effect::Unfollow => self.following = false,
                    Effect::FollowServers(mc) => {
                        assert_eq!(mc, mc_of(&self.thread));
                        assert!(!self.following_servers, "servers followed twice");
                        self.following_servers = true;
                    }
                    Effect::UnfollowServers => self.following_servers = false,
                    Effect::Call {
                        method,
                        payload,
                        then,
                        environment,
                    } => {
                        let list = if method == "preview.list" {
                            self.list(&payload)
                        } else {
                            Json::Null
                        };
                        self.held.push(Held {
                            environment,
                            method,
                            payload,
                            then,
                            list,
                        });
                    }
                    Effect::Notify { title, .. } => {
                        if title == "Could not open the page" {
                            self.link_errors += 1;
                        }
                    }
                    Effect::Open(url) => self.browsed(&url),
                    _ => {}
                }
            }
        }
    }

    /// A PreviewEvent to every watcher, as preview.ex emit/4.
    fn emit(&mut self, tab: &Json, kind: &str, mut fields: Json) {
        self.revision += 1;
        let object = fields.as_object_mut().unwrap();
        object.insert("type".into(), json!(kind));
        object.insert("threadId".into(), tab["threadId"].clone());
        object.insert("tabId".into(), tab["tabId"].clone());
        object.insert("serverEpoch".into(), json!(self.epoch()));
        object.insert("revision".into(), json!(self.revision));
        if self.following {
            self.previews.on_event(&fields);
            self.pump();
        }
    }

    /// The thread's tabs as the MC lists them now.
    fn list(&self, payload: &Json) -> Json {
        let sessions: Vec<Json> = self
            .tabs
            .iter()
            .filter(|t| t["threadId"] == payload["threadId"])
            .cloned()
            .collect();
        json!({"sessions": sessions, "serverEpoch": self.epoch(), "revision": self.revision})
    }

    fn index_of(&self, tab: &str) -> Option<usize> {
        self.tabs.iter().position(|t| t["tabId"] == tab)
    }

    fn new_tab(&mut self, thread: &str, url: &str) -> Json {
        self.opened += 1;
        let id = format!("tab-{}", self.opened);
        self.thread_of.insert(id.clone(), thread.to_owned());
        let mut nav = json!({"_tag": if url.is_empty() { "Idle" } else { "Success" }});
        if !url.is_empty() {
            nav["url"] = json!(url);
        }
        let tab = json!({"threadId": thread, "tabId": id, "navStatus": nav});
        self.tabs.push(tab.clone());
        self.emit(&tab.clone(), "opened", json!({"snapshot": tab}));
        tab
    }

    /// Whether one of the thread's tabs on the MC is at a loopback address
    /// at the port, which preview_forward.ex's grant asks.
    fn tab_at(&self, thread: &str, port: u16) -> bool {
        self.tabs.iter().any(|tab| {
            tab["threadId"] == thread
                && url::Url::parse(tab["navStatus"]["url"].as_str().unwrap_or(""))
                    .is_ok_and(|at| sim_loopback(&at) && sim_port_of(&at) == port)
        })
    }

    /// The browser opens `url`: a waiting link it is. One that does not
    /// forward opens as it is; one that does, through a forward granted for
    /// its thread at its port (at 127.0.0.1 for an address by number), or as
    /// it is when the connected MC is not here now, as the controller asks
    /// again on the answer that opens it. A link opened at once is taken
    /// first, so a waiting one is not taken for it.
    fn browsed(&mut self, url: &str) {
        let fits = |link: &Link| {
            if url == link.url && (!link.forwards || !self.here) {
                return true;
            }
            let Some(mut forwarded) = url::Url::parse(&link.url).ok().filter(|_| link.forwards)
            else {
                return false;
            };
            let port = sim_port_of(&forwarded);
            let by_number = !matches!(forwarded.host(), Some(url::Host::Domain(_)));
            forwarded.set_port(Some(forward_port_of(port))).unwrap();
            if by_number {
                forwarded.set_host(Some("127.0.0.1")).unwrap();
            }
            forwarded.as_str() == url
                && self
                    .granted
                    .iter()
                    .any(|(thread, at)| *thread == link.thread && *at == port)
        };
        let settled = self
            .links
            .iter()
            .position(|link| !link.forwards && fits(link));
        match settled.or_else(|| self.links.iter().position(fits)) {
            Some(at) => {
                self.links.remove(at);
            }
            None => self.stray.push(url.to_owned()),
        }
    }

    /// Answers the held call, or refuses it; a list `fresh` is read only
    /// now.
    fn answer(&mut self, at: usize, ok: bool, fresh: bool) {
        let mut call = self.held.remove(at);
        if fresh && call.method == "preview.list" {
            call.list = self.list(&call.payload);
        }
        let thread = call.payload["threadId"].as_str().unwrap_or("").to_owned();
        let routed = if call.method == "preview.forward" {
            call.environment == ENVIRONMENT
                && call.payload["environmentId"] == environment_of(&thread)
        } else {
            call.environment == environment_of(&thread)
        };
        if !routed {
            self.misrouted
                .push(format!("{} {thread} at {}", call.method, call.environment));
        }
        let port = call.payload["port"]
            .as_u64()
            .and_then(|p| u16::try_from(p).ok())
            .unwrap_or(0);
        let result = if !ok
            || (call.method == "preview.open" && self.tabs.len() >= MAX_TABS)
            || (call.method == "preview.forward" && !self.tab_at(&thread, port))
        {
            Err("no".to_owned())
        } else if call.method == "preview.list" {
            Ok(call.list)
        } else if call.method == "preview.close" {
            if let Some(index) = self.index_of(call.payload["tabId"].as_str().unwrap()) {
                let tab = self.tabs.remove(index);
                self.emit(&tab, "closed", json!({}));
            }
            Ok(Json::Null)
        } else if call.method == "preview.forward" {
            self.granted.push((thread, port));
            Ok(json!({"port": forward_port_of(port)}))
        } else {
            let url = call.payload["url"].as_str().unwrap_or("").to_owned();
            Ok(self.new_tab(&thread, &url))
        };
        if result.is_err() && matches!(call.then, Then::Show { .. }) {
            self.shows_failed += 1;
        }
        self.previews.answer(call.then, result);
        self.pump();
    }
}

#[derive(Clone, Debug)]
enum Action {
    SetThread(&'static str),
    SetActive(bool),
    Reload,
    UserClose(&'static str),
    UserNewTab,
    /// The user opens a link for the thread shown, from a reply or the
    /// address bar.
    OpenLink(&'static str),
    /// The connected MC is on this machine, or on another (as one reached
    /// over the network).
    SetHere(bool),
    SetEmbedded(bool),
    SetSuggesting(bool),
    /// The MC answers one held call (the `at`th, wrapping), or refuses it;
    /// a list read when asked, or only now.
    Answer(usize, bool, bool),
    /// The MC answers everything it holds, and what those answers make the
    /// client ask.
    AnswerAll,
    /// An agent opens a tab in a thread.
    McOpen(&'static str, &'static str),
    /// A tab goes to a page (or the same one again), or its page names
    /// itself.
    McNavigate(&'static str, &'static str, &'static str),
    /// A tab changes where no row shows it.
    McTouch(&'static str),
    /// A tab's page does not load.
    McFail(&'static str),
    McClose(&'static str),
    /// The MC starts again: the connection drops with what it held
    /// unanswered, and the client reconnects to a new epoch, revisions from
    /// the start, its browser's tabs gone (or, `keep`, some still open).
    McRestart(bool),
}

fn action() -> impl Strategy<Value = Action> {
    let thread = prop::sample::select(THREADS);
    let tab = || prop::sample::select(TABS);
    prop_oneof![
        1 => thread.clone().prop_map(Action::SetThread),
        1 => any::<bool>().prop_map(Action::SetActive),
        1 => Just(Action::Reload),
        1 => tab().prop_map(Action::UserClose),
        1 => Just(Action::UserNewTab),
        2 => prop::sample::select(LINKS).prop_map(Action::OpenLink),
        1 => any::<bool>().prop_map(Action::SetHere),
        1 => any::<bool>().prop_map(Action::SetEmbedded),
        1 => any::<bool>().prop_map(Action::SetSuggesting),
        2 => (0..4usize, prop::bool::weighted(0.8), any::<bool>())
            .prop_map(|(at, ok, fresh)| Action::Answer(at, ok, fresh)),
        1 => Just(Action::AnswerAll),
        2 => (thread, prop::sample::select(URLS)).prop_map(|(t, u)| Action::McOpen(t, u)),
        1 => (tab(), prop::sample::select(&URLS[1..]), prop::sample::select(&["", "App"][..]))
            .prop_map(|(t, u, title)| Action::McNavigate(t, u, title)),
        1 => tab().prop_map(Action::McTouch),
        1 => tab().prop_map(Action::McFail),
        1 => tab().prop_map(Action::McClose),
        1 => any::<bool>().prop_map(Action::McRestart),
    ]
}

fn rows(previews: &Previews) -> Vec<Vec<Value>> {
    (0..previews.row_count())
        .map(|r| {
            super::ROLES
                .iter()
                .map(|role| previews.data(r, role))
                .collect()
        })
        .collect()
}

fn row_of_tab(tab: &Json) -> Vec<Value> {
    super::ROLES
        .iter()
        .map(|role| Value::from(shown(tab, role).as_str()))
        .collect()
}

fn id_of(value: &Value) -> String {
    match value {
        Value::String(id) => id.to_string(),
        _ => String::new(),
    }
}

fn step(sim: &mut Sim, action: &Action) -> Result<(), TestCaseError> {
    let before = rows(&sim.previews);
    let before_redrawn = sim.mirror.redrawn.len();
    let before_resets = sim.mirror.resets;
    let mut counted = false;
    let mut showed = Vec::new();
    let mut tabbed = HashSet::new();
    let mut note = |sim: &mut Sim| {
        let notes = sim.previews.take_notes();
        counted |= notes.contains(&PreviewNote::Count);
        for note in notes {
            match note {
                PreviewNote::Show(tab) => showed.push(tab),
                PreviewNote::Tab(tab) => {
                    tabbed.insert(tab);
                }
                _ => {}
            }
        }
    };
    match action {
        Action::SetThread(thread) => {
            (*thread).clone_into(&mut sim.thread);
            sim.previews
                .set_thread(environment_of(thread), thread, mc_of(thread));
        }
        Action::SetActive(active) => {
            sim.active = *active;
            sim.previews.set_active(*active);
        }
        Action::Reload => sim.previews.reload(),
        Action::UserClose(tab) => sim.previews.close(tab),
        Action::UserNewTab => sim.previews.new_tab(),
        Action::OpenLink(url) => {
            if !sim.thread.is_empty() {
                let remote = environment_of(&sim.thread) != ENVIRONMENT;
                let loopback = url::Url::parse(url).is_ok_and(|at| sim_loopback(&at));
                let forwards = remote && loopback && sim.here;
                // Embedded, a page on this machine opens in a tab of the
                // panel rather than the system browser.
                if !(sim.embedded && loopback && !forwards) {
                    sim.links.push(Link {
                        thread: sim.thread.clone(),
                        url: (*url).to_owned(),
                        forwards,
                    });
                }
                sim.previews.open_address(url);
            }
        }
        Action::SetHere(here) => {
            sim.here = *here;
            sim.previews.set_connection(ENVIRONMENT, *here);
        }
        Action::SetEmbedded(embedded) => {
            sim.embedded = *embedded;
            sim.previews.set_embedded(*embedded);
        }
        Action::SetSuggesting(suggesting) => {
            sim.suggesting = *suggesting;
            sim.previews.set_suggesting(*suggesting);
        }
        Action::Answer(at, ok, fresh) => {
            if !sim.held.is_empty() {
                let at = at % sim.held.len();
                sim.pump();
                note(sim);
                sim.answer(at, *ok, *fresh);
            }
        }
        Action::AnswerAll => {
            for _ in 0..8 {
                if sim.held.is_empty() {
                    break;
                }
                while !sim.held.is_empty() {
                    sim.answer(0, true, false);
                    note(sim);
                }
            }
        }
        Action::McOpen(thread, url) => {
            if sim.tabs.len() < MAX_TABS {
                sim.new_tab(thread, url);
            }
        }
        Action::McNavigate(tab, url, title) => {
            if let Some(at) = sim.index_of(tab) {
                sim.tabs[at]["navStatus"] = json!({"_tag": "Success", "url": url, "title": title});
                let snapshot = sim.tabs[at].clone();
                sim.emit(
                    &snapshot.clone(),
                    "navigated",
                    json!({"snapshot": snapshot}),
                );
            }
        }
        Action::McTouch(tab) => {
            if let Some(at) = sim.index_of(tab) {
                let touched = sim.tabs[at]["updatedAt"].as_i64().unwrap_or(0) + 1;
                sim.tabs[at]["updatedAt"] = json!(touched);
                let snapshot = sim.tabs[at].clone();
                sim.emit(
                    &snapshot.clone(),
                    "navigated",
                    json!({"snapshot": snapshot}),
                );
            }
        }
        Action::McFail(tab) => {
            if let Some(at) = sim.index_of(tab) {
                let url = sim.tabs[at]["navStatus"]["url"]
                    .as_str()
                    .unwrap_or("")
                    .to_owned();
                sim.tabs[at]["navStatus"] =
                    json!({"_tag": "LoadFailed", "url": url, "description": "refused"});
                let snapshot = sim.tabs[at].clone();
                sim.emit(
                    &snapshot,
                    "failed",
                    json!({"url": url, "description": "refused"}),
                );
            }
        }
        Action::McClose(tab) => {
            if let Some(at) = sim.index_of(tab) {
                let tab = sim.tabs.remove(at);
                sim.emit(&tab, "closed", json!({}));
            }
        }
        Action::McRestart(keep) => {
            // Every call in flight fails as the socket closes, then the MC
            // is back on a new epoch and the subscriptions are sent again.
            for call in std::mem::take(&mut sim.held) {
                if matches!(call.then, Then::Show { .. }) {
                    sim.shows_failed += 1;
                }
                sim.previews.answer(call.then, Err("closed".into()));
                note(sim);
            }
            sim.previews.ready_changed(false);
            sim.epoch += 1;
            sim.revision = 0;
            if !keep {
                sim.tabs.clear();
            }
            sim.previews.ready_changed(true);
        }
    }
    sim.pump();
    note(sim);
    // The view follows; a row that stayed the same is not redrawn, and
    // nothing resets for no change.
    sim.mirror.follow(&mut sim.previews);
    let now = rows(&sim.previews);
    prop_assert!(
        now.len() == before.len() || counted,
        "the count changed unsaid"
    );
    prop_assert!(
        sim.mirror.resets == before_resets || now != before,
        "a reset for nothing"
    );
    for (key, _) in &sim.mirror.redrawn[before_redrawn..] {
        let Some(at) = sim.mirror.keys.iter().position(|k| k == key) else {
            continue;
        };
        let tab = &now[at][0];
        if let Some(old) = before.iter().find(|row| row[0] == *tab) {
            prop_assert!(*old != now[at], "a repaint for nothing: {:?}", tab);
        }
    }
    let mut ids = HashSet::new();
    let mut empty = String::new();
    for row in &now {
        let (Value::String(id), Value::String(url)) = (&row[0], &row[1]) else {
            return Err(TestCaseError::fail("tabId and url are text"));
        };
        prop_assert_eq!(sim.thread_of.get(&id.to_string()), Some(&sim.thread));
        prop_assert!(ids.insert(id.to_string()), "{} shown twice", id);
        if empty.is_empty() && url.is_empty() {
            empty = id.to_string();
        }
    }
    prop_assert_eq!(sim.previews.empty_tab(), empty.as_str());
    prop_assert_eq!(sim.previews.count(), now.len());
    prop_assert!(sim.misrouted.is_empty(), "misrouted {:?}", sim.misrouted);
    prop_assert!(sim.stray.is_empty(), "opened for no link {:?}", sim.stray);
    prop_assert!(
        sim.links.iter().all(|link| link.forwards),
        "a link that does not forward did not open at once"
    );
    // Once nothing is held, every link opened or said why not.
    if sim.held.is_empty() {
        prop_assert_eq!(sim.links.len() + sim.shows_failed, sim.link_errors);
        sim.links.clear();
        sim.link_errors = 0;
        sim.shows_failed = 0;
    }
    // The servers are followed with the previews, and embedded only while
    // something offers them.
    prop_assert_eq!(
        sim.following_servers,
        sim.following && (!sim.embedded || sim.suggesting)
    );
    // A tab is shown only where the panel shows tabs, and only one the MC
    // has for the thread shown, listed or not yet (its page fills in once
    // it is).
    prop_assert!(
        showed.is_empty() || sim.embedded,
        "shown unembedded {:?}",
        showed
    );
    for tab in &showed {
        prop_assert_eq!(sim.thread_of.get(tab), Some(&sim.thread), "{} shown", tab);
    }
    // Every row that came, went or changed says so to its page.
    for row in now.iter().filter(|row| !before.contains(row)) {
        prop_assert!(
            tabbed.contains(&id_of(&row[0])),
            "{:?} changed unsaid",
            row[0]
        );
    }
    for row in before
        .iter()
        .filter(|row| !now.iter().any(|kept| kept[0] == row[0]))
    {
        prop_assert!(tabbed.contains(&id_of(&row[0])), "{:?} went unsaid", row[0]);
    }
    if !sim.held.is_empty() || !sim.active || sim.thread.is_empty() {
        return Ok(());
    }
    prop_assert_ne!(sim.previews.status(), "loading");
    if sim.previews.status() != "ready" {
        return Ok(());
    }
    let want: Vec<Vec<Value>> = sim
        .tabs
        .iter()
        .filter(|t| t["threadId"] == sim.thread.as_str())
        .map(row_of_tab)
        .collect();
    prop_assert_eq!(now, want);
    Ok(())
}

/// A link asked for a thread on another MC, answered after the user went to
/// one on the connected MC and back on this machine, opens through the
/// forward; the next thread's link opens as it is.
#[test]
fn a_link_for_a_thread_left_behind_opens_through_its_forward() {
    let link = "http://127.0.0.1:5173/app?q=1#top";
    let mut sim = Sim::new();
    for action in [
        Action::SetThread("t2"),
        Action::OpenLink(link),
        Action::SetThread("t1"),
        Action::SetHere(false),
        Action::SetHere(true),
        Action::OpenLink(link),
        Action::AnswerAll,
    ] {
        step(&mut sim, &action).unwrap();
    }
    assert_eq!(sim.granted, vec![("t2".to_owned(), 5173)]);
}

/// A link asked for a thread on another MC while the connected MC was here
/// waits on the MC; one opened for a thread on the connected MC opens as it
/// is at once, even at the same address. The waiting one is decided when its
/// answer comes, by where the connected MC is then: here again, so through
/// the forward.
#[test]
fn a_link_opened_at_once_does_not_take_one_waiting_on_the_mc() {
    let link = "http://127.0.0.1:5173/app?q=1#top";
    let mut sim = Sim::new();
    for action in [
        Action::SetThread("t2"),
        Action::OpenLink(link),
        Action::SetHere(false),
        Action::SetThread("t1"),
        Action::OpenLink(link),
        Action::SetThread("t1"),
        Action::SetHere(true),
        Action::AnswerAll,
    ] {
        step(&mut sim, &action).unwrap();
    }
    assert_eq!(sim.granted, vec![("t2".to_owned(), 5173)]);
}

/// A tab closed while the list asked after a restart is on its way, which
/// that list says is gone, stays gone when the MC then refuses the close.
#[test]
fn a_close_refused_after_the_list_says_the_tab_is_gone_brings_nothing_back() {
    let mut sim = Sim::new();
    for action in [
        Action::McOpen("t1", ""),
        Action::SetThread("t1"),
        Action::UserNewTab,
        Action::McOpen("t1", ""),
        Action::McOpen("t1", ""),
        Action::SetActive(true),
        Action::AnswerAll,
        Action::McRestart(false),
        Action::UserClose("tab-1"),
        Action::Answer(0, true, false),
        Action::Answer(0, false, false),
    ] {
        step(&mut sim, &action).unwrap();
    }
}

/// A close the MC refuses brings the tab back among the tabs that were before
/// it, not at the row it had, which tabs closed and opened since have moved.
#[test]
fn a_refused_close_brings_the_tab_back_in_the_mcs_order() {
    let mut sim = Sim::new();
    for action in [
        Action::SetActive(true),
        Action::McOpen("t2", ""),
        Action::McOpen("t2", ""),
        Action::SetThread("t2"),
        Action::Answer(0, true, false),
        Action::UserClose("tab-2"),
        Action::McOpen("t2", ""),
        Action::UserClose("tab-1"),
        Action::UserNewTab,
        Action::Answer(3, false, false),
        Action::AnswerAll,
    ] {
        step(&mut sim, &action).unwrap();
    }
}

/// A close refused after the reload that listed the tab again brings it
/// back among the tabs before it.
#[test]
fn a_close_refused_after_a_reload_brings_the_tab_back_in_the_mcs_order() {
    let mut sim = Sim::new();
    for action in [
        Action::SetThread("t2"),
        Action::OpenLink("http://localhost:3000/"),
        Action::OpenLink("http://localhost:3000/"),
        Action::Answer(0, true, false),
        Action::Reload,
        Action::AnswerAll,
        Action::UserClose("tab-2"),
        Action::SetActive(true),
        Action::Answer(1, true, false),
        Action::Answer(0, false, false),
    ] {
        step(&mut sim, &action).unwrap();
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 256, ..ProptestConfig::default() })]

    /// The previews list is the MC's tabs of the thread shown, redrawn only
    /// where they changed, and a link opens where it should.
    #[test]
    fn the_previews_are_the_mcs_tabs_of_the_thread_shown(
        actions in prop::collection::vec(action(), 1..50)
    ) {
        let mut sim = Sim::new();
        for action in &actions {
            step(&mut sim, action)?;
        }
    }
}
