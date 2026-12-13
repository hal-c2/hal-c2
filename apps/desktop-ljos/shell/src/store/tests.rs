//! The fold, frame by frame, as desktop-qt's ShellStore applies them.

use super::*;

const ORIGIN: &str = "http://127.0.0.1:3773";
const AT: &str = "2026-09-23T09:00:00Z";

fn frame(value: Value) -> Frame {
    value.as_object().cloned().unwrap()
}

fn env(id: &str) -> Value {
    json!({"environmentId": id, "label": id, "capabilities": {"threadSnooze": true, "pullRequests": true}})
}

fn thread(id: &str) -> Value {
    json!({"id": id, "projectId": "p1", "title": id, "createdAt": AT, "updatedAt": AT})
}

fn project(id: &str, created: &str) -> Value {
    json!({"id": id, "title": id, "workspaceRoot": format!("/w/{id}"), "createdAt": created, "updatedAt": created})
}

/// A whole cluster: `mc-a` serving env-a with p1 and t1, t2.
fn snapshot() -> Frame {
    frame(json!({
        "t": "shell",
        "mcs": [{"mc": "mc-a", "environment": env("env-a"), "online": true, "epoch": "e1", "rev": 4}],
        "rows": [
            ["mc-a", "p1", "project", project("p1", AT)],
            ["mc-a", "t1", "thread", thread("t1")],
            ["mc-a", "t2", "thread", thread("t2")],
        ],
    }))
}

fn keys(store: &ShellStore) -> Vec<String> {
    let mut keys: Vec<String> = store.threads().iter().map(|t| t.key()).collect();
    keys.sort();
    keys
}

#[test]
fn a_snapshot_is_the_cluster() {
    let mut store = ShellStore::default();
    assert!(!store.synchronized());
    assert!(store.apply(&snapshot()));
    assert!(store.synchronized() && !store.previewing());
    assert_eq!(store.snapshots(), 1);
    assert_eq!(keys(&store), ["env-a:t1", "env-a:t2"]);
    assert_eq!(store.projects()[0].key(), "env-a:p1");
    assert_eq!(store.environments(), ["env-a"]);
    assert_eq!(store.mc_serving("env-a"), "mc-a");
    assert_eq!(store.environment_of("mc-a"), "env-a");
    assert!(store.capabilities("env-a").snooze);
    assert!(store.supports("env-a", "pullRequests"));
    assert!(store.thread_online("env-a:t1"));
    assert_eq!(store.have(), json!({"mc-a": ["e1", 4]}));
    assert!(!store.apply(&frame(json!({"t": "unknown"}))));
}

#[test]
fn row_changes_put_delete_and_reset() {
    let mut store = ShellStore::default();
    store.apply(&snapshot());
    store.apply(&frame(json!({
        "t": "shell.rows", "mc": "mc-a", "epoch": "e1", "rev": 5,
        "rows": [["t3", "thread", thread("t3")], ["t1", "thread", {"id": "t1", "deletedAt": AT}], ["x", "other", {}]],
    })));
    assert_eq!(keys(&store), ["env-a:t2", "env-a:t3"]);
    assert_eq!(store.have(), json!({"mc-a": ["e1", 5]}));
    store.apply(&frame(json!({
        "t": "shell.rows", "mc": "mc-a", "reset": true,
        "rows": [["t9", "thread", thread("t9")]],
    })));
    assert_eq!(keys(&store), ["env-a:t9"]);
    assert!(store.projects().is_empty());
    // No version given: none to resume from.
    assert_eq!(store.have(), json!({}));
}

#[test]
fn an_offline_mc_keeps_its_rows_and_a_removed_one_takes_them() {
    let mut store = ShellStore::default();
    store.apply(&snapshot());
    store.apply(&frame(
        json!({"t": "shell.mc", "mc": "mc-a", "online": false}),
    ));
    assert_eq!(keys(&store).len(), 2);
    assert!(!store.environment_online("env-a"));
    store.apply(&frame(
        json!({"t": "shell.mc", "mc": "mc-a", "removed": true}),
    ));
    assert!(keys(&store).is_empty());
    assert!(!store.serves_environment("env-a"));
}

#[test]
fn a_moved_thread_is_listed_where_it_lives() {
    let mut store = ShellStore::default();
    let moving = json!({"id": "t1", "projectId": "p1", "title": "t1", "createdAt": AT, "updatedAt": AT,
                        "moving": {"environmentId": "env-b", "label": "Laptop"}});
    store.apply(&frame(json!({
        "t": "shell",
        "mcs": [
            {"mc": "mc-a", "environment": env("env-a"), "online": true},
            {"mc": "mc-b", "environment": env("env-b"), "online": true},
        ],
        "rows": [["mc-a", "t1", "thread", moving]],
    })));
    // On its way: still where it was, saying where it goes.
    assert_eq!(keys(&store), ["env-a:t1"]);
    assert_eq!(
        store.thread("env-a:t1").unwrap().moving_to.as_deref(),
        Some("Laptop")
    );

    // Arrived: the old machine's copy steps aside, then becomes a record.
    store.apply(&frame(
        json!({"t": "shell.rows", "mc": "mc-b", "rows": [["t1", "thread", thread("t1")]]}),
    ));
    assert_eq!(keys(&store), ["env-b:t1"]);
    assert_eq!(store.located("env-a:t1"), "env-b:t1");
    store.apply(&frame(json!({"t": "shell.rows", "mc": "mc-a",
        "rows": [["t1", "thread", {"id": "t1", "movedTo": {"environmentId": "env-b"}}]]})));
    assert_eq!(keys(&store), ["env-b:t1"]);
    assert!(store.thread("env-a:t1").is_none());
    assert!(store.thread_row("env-a:t1").is_some());

    // The new machine's rows are not in yet: the record points the way.
    store.apply(&frame(
        json!({"t": "shell.rows", "mc": "mc-b", "reset": true, "rows": []}),
    ));
    assert_eq!(store.located("env-a:t1"), "env-b:t1");
    assert_eq!(store.located("env-a:nothing"), "env-a:nothing");
}

#[test]
fn projects_list_by_creation() {
    let mut store = ShellStore::default();
    store.apply(&frame(json!({
        "t": "shell",
        "mcs": [{"mc": "mc-a", "environment": env("env-a")}],
        "rows": [
            ["mc-a", "late", "project", project("late", "2026-09-02T00:00:00Z")],
            ["mc-a", "early", "project", project("early", "2026-09-01T00:00:00Z")],
        ],
    })));
    let ids: Vec<String> = store.projects().into_iter().map(|p| p.id).collect();
    assert_eq!(ids, ["early", "late"]);
    assert!(store.project("env-a:late").is_some());
    assert!(store.project("late").is_none());
    assert_eq!(store.project_rows("env-a").len(), 2);
}

#[test]
fn a_refused_subscription_says_why_until_a_snapshot() {
    let mut store = ShellStore::default();
    store.apply(&frame(json!({"t": "error"})));
    assert_eq!(
        store.problem(),
        "The MC did not send its projects and threads."
    );
    store.apply(&frame(json!({"t": "error", "reason": "No."})));
    assert_eq!(store.problem(), "No.");
    store.apply(&snapshot());
    assert_eq!(store.problem(), "");
}

#[test]
fn an_environment_change_is_its_new_descriptor() {
    let mut store = ShellStore::default();
    store.apply(&snapshot());
    store.apply(&frame(json!({"t": "shell.environment", "mc": "mc-a",
        "environment": {"environmentId": "env-a", "capabilities": {"threadSettlement": true}}})));
    let caps = store.capabilities("env-a");
    assert!(caps.settlement && !caps.snooze);
}

fn cached(dir: &std::path::Path) -> ShellStore {
    ShellStore::new(Some(Rc::new(LocalCache::open(Some(dir)))))
}

/// What the cache answered the store's last read with, held as the shell's
/// loop does once it is woken.
fn kept(store: &mut ShellStore) -> Changes {
    store.cache().cloned().unwrap().drain();
    store.take_kept()
}

#[test]
fn kept_rows_preview_until_the_mc_answers_and_resume_from_their_version() {
    let dir = tempfile::tempdir().unwrap();
    {
        let mut store = cached(dir.path());
        store.open(ORIGIN);
        store.apply(&snapshot());
        store.apply(&frame(
            json!({"t": "shell.rows", "mc": "mc-a", "epoch": "e1", "rev": 6,
            "rows": [["t3", "thread", thread("t3")]]}),
        ));
        // Dropped with a change unflushed: it is written then.
    }
    let mut store = cached(dir.path());
    // Nothing waits on the cache: its rows come in later.
    assert_eq!(
        store.open(&format!("{ORIGIN}/some/path?q=1")),
        Changes::default()
    );
    assert!(keys(&store).is_empty());
    assert_eq!(kept(&mut store), Changes::changed(true));
    assert!(store.previewing() && !store.synchronized());
    assert_eq!(keys(&store), ["env-a:t1", "env-a:t2", "env-a:t3"]);
    assert_eq!(store.have(), json!({"mc-a": ["e1", 6]}));
    assert!(!store.flush_due(), "what was read is owed to no one");

    // The MC sends only what changed since.
    store.apply(&frame(json!({
        "t": "shell",
        "mcs": [{"mc": "mc-a", "environment": env("env-a"), "online": true, "reset": false, "epoch": "e1", "rev": 7}],
        "rows": [["mc-a", "t2", "thread", {"id": "t2", "deletedAt": AT}]],
    })));
    assert!(store.synchronized() && !store.previewing());
    assert_eq!(keys(&store), ["env-a:t1", "env-a:t3"]);

    // Kept the same way: what the next start sees.
    drop(store);
    let mut store = cached(dir.path());
    store.show_kept();
    assert!(kept(&mut store).changed);
    assert_eq!(store.origin(), ORIGIN);
    assert_eq!(keys(&store), ["env-a:t1", "env-a:t3"]);
}

#[test]
fn another_origin_shows_nothing_of_the_first() {
    let dir = tempfile::tempdir().unwrap();
    let mut store = cached(dir.path());
    store.open(ORIGIN);
    store.apply(&snapshot());
    assert_eq!(store.open(ORIGIN), Changes::default());
    let other = store.open("http://10.0.0.2:3773");
    assert_eq!(
        other,
        Changes {
            changed: true,
            origin_changed: true
        }
    );
    assert!(keys(&store).is_empty());
    assert!(!store.previewing());
    // show_kept is only for a store that has no origin yet.
    store.show_kept();
    assert_eq!(kept(&mut store), Changes::default());
}

#[test]
fn kept_rows_for_where_the_store_no_longer_is_are_not_held() {
    let dir = tempfile::tempdir().unwrap();
    {
        let mut store = cached(dir.path());
        store.open(ORIGIN);
        store.apply(&snapshot());
    }
    // Opened elsewhere before the first answer came in.
    let mut store = cached(dir.path());
    store.open(ORIGIN);
    store.open("http://10.0.0.2:3773");
    assert_eq!(kept(&mut store), Changes::default());
    assert!(keys(&store).is_empty() && !store.previewing());
    // Its MC answered first.
    let mut store = cached(dir.path());
    store.open(ORIGIN);
    store.apply(&frame(json!({"t": "shell", "mcs": [], "rows": []})));
    assert_eq!(kept(&mut store), Changes::default());
    assert!(keys(&store).is_empty() && store.synchronized());
}

#[test]
fn an_mc_that_leaves_takes_its_cached_threads() {
    let dir = tempfile::tempdir().unwrap();
    let cache = Rc::new(LocalCache::open(Some(dir.path())));
    let mut store = ShellStore::new(Some(cache.clone()));
    store.open(ORIGIN);
    store.apply(&snapshot());
    cache.store_thread(cache::ThreadUpdate {
        key: "env-a:t1".into(),
        cursor: cache::Cursor {
            handle: "h".into(),
            offset: 1,
            floor: None,
        },
        replace: true,
        ..cache::ThreadUpdate::default()
    });
    let found = |key: &str| {
        let slot = Rc::new(Cell::new(false));
        let seen = slot.clone();
        cache.load_thread(key, move |t| seen.set(t.found()));
        cache.drain();
        slot.get()
    };
    assert!(found("env-a:t1"));
    store.apply(&frame(json!({"t": "shell", "mcs": [], "rows": []})));
    assert!(!found("env-a:t1"));
    assert!(store.environments().is_empty());
}

#[test]
fn clearing_lets_go_of_everything() {
    let dir = tempfile::tempdir().unwrap();
    let mut store = cached(dir.path());
    store.open(ORIGIN);
    store.apply(&snapshot());
    let cleared = Rc::new(Cell::new(false));
    let done = cleared.clone();
    store.clear(move |ok| done.set(ok));
    kept(&mut store);
    assert!(cleared.get());
    assert!(store.synchronized() && keys(&store).is_empty());
    assert_eq!(store.origin(), "");
    drop(store);
    let mut store = cached(dir.path());
    store.open(ORIGIN);
    assert_eq!(kept(&mut store), Changes::default());
    assert!(!store.previewing());
}

#[test]
fn origins_are_keyed_without_path_or_credentials() {
    assert_eq!(
        origin_key("http://me:pw@host:3773/a?b#c"),
        "http://host:3773"
    );
    assert_eq!(origin_key("https://host"), "https://host");
    assert_eq!(origin_key("not a url"), "not a url");
}

/// Found by store_prop: a machine that left while the shell was away, with
/// the MC answering before the cache did, stayed kept and showed at the next
/// start.
#[test]
fn a_machine_that_left_while_away_is_not_kept_when_its_mc_answers_first() {
    let dir = tempfile::tempdir().unwrap();
    {
        let mut store = cached(dir.path());
        store.open(ORIGIN);
        store.apply(&snapshot());
    }
    {
        let mut store = cached(dir.path());
        store.open(ORIGIN);
        store.apply(&frame(json!({"t": "shell", "mcs": [], "rows": []})));
        assert_eq!(kept(&mut store), Changes::default());
    }
    let mut store = cached(dir.path());
    store.open(ORIGIN);
    assert_eq!(kept(&mut store), Changes::default());
    assert!(keys(&store).is_empty());
}

/// Studio's link lists `mc-s`, serving studio with t9.
fn studio_snapshot() -> Frame {
    frame(json!({
        "t": "shell",
        "mcs": [{"mc": "mc-s", "environment": env("studio"), "online": true, "epoch": "s1", "rev": 2}],
        "rows": [["mc-s", "t9", "thread", thread("t9")]],
    }))
}

#[test]
fn a_link_lists_its_environment_beside_the_shells() {
    let mut store = ShellStore::default();
    let studio = Client::Link("studio".into());
    assert!(store.add_link("studio"));
    assert!(!store.add_link("studio"));
    // Linked but not heard: the link serves it.
    assert_eq!(store.link_serving("studio").as_deref(), Some("studio"));
    assert!(store.apply(&snapshot()));
    assert!(store.apply_from(&studio_snapshot(), &studio));
    assert_eq!(keys(&store), ["env-a:t1", "env-a:t2", "studio:t9"]);
    assert_eq!(store.link_of("mc-s").as_deref(), Some("studio"));
    assert_eq!(store.link_of("mc-a"), None);
    assert_eq!(store.link_serving("env-a"), None);
    assert_eq!(store.have(), json!({"mc-a": ["e1", 4]}));
    assert_eq!(store.have_for(&studio), json!({"mc-s": ["s1", 2]}));
    // The shell's own snapshot does not speak for studio's MC, nor studio's
    // for the shell's.
    assert!(store.apply(&snapshot()));
    assert!(store.apply_from(
        &frame(json!({"t": "shell", "mcs": [], "rows": []})),
        &studio
    ));
    assert_eq!(keys(&store), ["env-a:t1", "env-a:t2"]);
    assert_eq!(store.snapshots(), 2);
}

#[test]
fn a_links_error_is_not_the_shells_problem() {
    let mut store = ShellStore::default();
    let studio = Client::Link("studio".into());
    store.add_link("studio");
    assert!(store.apply(&snapshot()));
    let error = frame(json!({"t": "error", "message": "studio is down"}));
    assert!(!store.apply_from(&error, &studio));
    assert!(store.problem().is_empty());
}

#[test]
fn removing_a_link_forgets_its_mcs_only_when_told() {
    let mut store = ShellStore::default();
    let studio = Client::Link("studio".into());
    store.add_link("studio");
    store.apply(&snapshot());
    store.apply_from(&studio_snapshot(), &studio);
    // Closed for now: its rows stay, listed by no client.
    assert!(!store.remove_link("studio", false));
    assert_eq!(keys(&store), ["env-a:t1", "env-a:t2", "studio:t9"]);
    assert_eq!(store.link_of("mc-s"), None);
    // Linked again and removed for good: they go.
    store.add_link("studio");
    assert!(store.remove_link("studio", true));
    assert_eq!(keys(&store), ["env-a:t1", "env-a:t2"]);
    assert!(store.links().is_empty());
}

/// The shell's own MC lists member `mc-c`, which is saved as an environment
/// too; the own MC's snapshot of it, with t1 and t2.
fn cluster_with_c() -> Frame {
    frame(json!({
        "t": "shell",
        "mcs": [{"mc": "mc-c", "environment": env("env-c"), "online": true, "epoch": "e", "rev": 1}],
        "rows": [
            ["mc-c", "t1", "thread", thread("t1")],
            ["mc-c", "t2", "thread", thread("t2")],
        ],
    }))
}

/// #1756: whichever client spoke last for a member, removing the saved
/// environment keeps what the shell's own MC still lists, rows and version.
#[test]
fn removing_a_saved_environment_keeps_a_member_the_shell_still_lists() {
    for link_last in [false, true] {
        let mut store = ShellStore::default();
        let link = Client::Link("env-c".into());
        store.add_link("env-c");
        if link_last {
            store.apply(&cluster_with_c());
            store.apply_from(&cluster_with_c(), &link);
        } else {
            store.apply_from(&cluster_with_c(), &link);
            store.apply(&cluster_with_c());
        }
        // Handed to the shell's own MC, nothing was removed: no rebuild.
        assert!(!store.remove_link("env-c", true), "link last: {link_last}");
        assert_eq!(
            keys(&store),
            ["env-c:t1", "env-c:t2"],
            "link last: {link_last}"
        );
        assert_eq!(store.have(), json!({"mc-c": ["e", 1]}));
        assert_eq!(store.link_of("mc-c"), None);
        // A live row from the shell's own MC lands beside them.
        store.apply(&frame(json!({
            "t": "shell.rows", "mc": "mc-c", "epoch": "e", "rev": 2,
            "rows": [["t1", "thread", thread("t1")]],
        })));
        assert_eq!(
            keys(&store),
            ["env-c:t1", "env-c:t2"],
            "link last: {link_last}"
        );
        assert_eq!(store.have(), json!({"mc-c": ["e", 2]}));
    }
}

/// A link's snapshot that stops listing a member the shell's own MC lists
/// leaves it to the shell's.
#[test]
fn a_link_that_stops_listing_a_member_leaves_it_to_the_shell() {
    let mut store = ShellStore::default();
    let link = Client::Link("env-c".into());
    store.add_link("env-c");
    store.apply(&cluster_with_c());
    store.apply_from(&cluster_with_c(), &link);
    store.apply_from(&frame(json!({"t": "shell", "mcs": [], "rows": []})), &link);
    assert_eq!(keys(&store), ["env-c:t1", "env-c:t2"]);
    assert_eq!(store.have(), json!({"mc-c": ["e", 1]}));
    assert_eq!(store.have_for(&link), json!({}));
}

/// A saved environment's cached MC outlives the shell's first snapshot when
/// the environment is linked (or, blocked, reserved) before it, as the shell
/// does at start: that snapshot does not speak for it.
#[test]
fn a_saved_environments_cached_mc_survives_the_shells_first_snapshot() {
    let dir = tempfile::tempdir().unwrap();
    {
        let mut store = cached(dir.path());
        store.open(ORIGIN);
        store.add_link("studio");
        store.apply(&snapshot());
        store.apply_from(&studio_snapshot(), &Client::Link("studio".into()));
    }
    let mut store = cached(dir.path());
    store.open(ORIGIN);
    kept(&mut store);
    assert_eq!(keys(&store), ["env-a:t1", "env-a:t2", "studio:t9"]);
    // Offline or blocked: linked, but its link says nothing yet.
    store.add_link("studio");
    store.apply(&snapshot());
    assert_eq!(keys(&store), ["env-a:t1", "env-a:t2", "studio:t9"]);
    assert_eq!(store.have(), json!({"mc-a": ["e1", 4]}));
    assert_eq!(
        store.have_for(&Client::Link("studio".into())),
        json!({"mc-s": ["s1", 2]})
    );
    // Unclaimed but linked: what is addressed to it goes to studio's link.
    assert_eq!(store.link_of("mc-s").as_deref(), Some("studio"));
}

/// The same when the shell's first snapshot lands before the cache's read:
/// the read holds the linked environment's MC, and the cache keeps it.
#[test]
fn a_saved_environments_cached_mc_survives_a_snapshot_that_lands_before_the_cache() {
    let dir = tempfile::tempdir().unwrap();
    {
        let mut store = cached(dir.path());
        store.open(ORIGIN);
        store.add_link("studio");
        store.apply(&snapshot());
        store.apply_from(&studio_snapshot(), &Client::Link("studio".into()));
    }
    for _ in 0..2 {
        let mut store = cached(dir.path());
        store.open(ORIGIN);
        store.add_link("studio");
        store.apply(&snapshot());
        assert!(kept(&mut store).changed);
        assert_eq!(keys(&store), ["env-a:t1", "env-a:t2", "studio:t9"]);
        assert_eq!(store.link_of("mc-s").as_deref(), Some("studio"));
    }
}

/// A link that keeps which subscriptions are live on it.
#[derive(Default)]
struct Recorder {
    live: RefCell<Vec<u64>>,
    next: Cell<u64>,
}

impl Mc for Recorder {
    fn is_ready(&self) -> bool {
        true
    }
    fn environment(&self) -> String {
        "studio".into()
    }
    fn call(&self, _: &str, _: &str, _: crate::json::Json, _: crate::mc::Reply) {}
    fn subscribe(
        &self,
        _: crate::json::Json,
        _: crate::mc::OnFrame,
        _: Option<crate::mc::Resume>,
    ) -> SubId {
        let id = self.next.get() + 1;
        self.next.set(id);
        self.live.borrow_mut().push(id);
        SubId(id)
    }
    fn unsubscribe(&self, id: SubId) {
        self.live.borrow_mut().retain(|live| *live != id.0);
    }
    fn more(&self, _: SubId, _: u32) {}
    fn on_ready_changed(&self, _: crate::mc::OnReady) {}
}

#[test]
fn a_store_opened_at_another_mc_subscribes_each_link_again() {
    let engine = ljos::App::new("test")
        .register(crate::register)
        .build_engine();
    let own: Rc<dyn Mc> = Rc::new(Recorder::default());
    install(&engine, &own, None);
    open(&engine, "ws://a");
    let link = Rc::new(Recorder::default());
    add_link(&engine, "studio", link.clone());
    assert_eq!(*link.live.borrow(), [1]);
    // The same MC again: the link's subscription stands.
    open(&engine, "ws://a");
    assert_eq!(*link.live.borrow(), [1]);
    // Another: the rows went, so the link asks for its snapshot anew.
    open(&engine, "ws://b");
    assert_eq!(*link.live.borrow(), [2]);
    assert!(with(&engine, |s| s.links().contains("studio")));
}

/// A link that answers before the cache still leaves the shell's own MC to
/// the cache: its kept rows preview until it answers.
#[test]
fn a_links_snapshot_before_the_cache_still_holds_the_shells_kept_rows() {
    let dir = tempfile::tempdir().unwrap();
    {
        let mut store = cached(dir.path());
        store.open(ORIGIN);
        store.add_link("studio");
        store.apply(&snapshot());
        store.apply_from(&studio_snapshot(), &Client::Link("studio".into()));
    }
    let mut store = cached(dir.path());
    store.open(ORIGIN);
    store.add_link("studio");
    store.apply_from(&studio_snapshot(), &Client::Link("studio".into()));
    assert!(kept(&mut store).changed);
    assert!(store.previewing() && !store.synchronized());
    assert_eq!(keys(&store), ["env-a:t1", "env-a:t2", "studio:t9"]);
}

/// A link that answered without an MC it listed before: that MC left while
/// the shell was away, so the cache's copy is not shown and goes.
#[test]
fn a_links_mc_it_no_longer_lists_is_not_restored_from_the_cache() {
    let dir = tempfile::tempdir().unwrap();
    {
        let mut store = cached(dir.path());
        store.open(ORIGIN);
        store.add_link("studio");
        store.apply(&snapshot());
        store.apply_from(&studio_snapshot(), &Client::Link("studio".into()));
    }
    let empty = frame(json!({"t": "shell", "mcs": [], "rows": []}));
    {
        let mut store = cached(dir.path());
        store.open(ORIGIN);
        store.add_link("studio");
        store.apply_from(&empty, &Client::Link("studio".into()));
        store.apply(&snapshot());
        kept(&mut store);
        assert_eq!(keys(&store), ["env-a:t1", "env-a:t2"]);
        assert_eq!(store.link_of("mc-s"), None);
    }
    let mut store = cached(dir.path());
    store.open(ORIGIN);
    assert!(kept(&mut store).changed);
    assert_eq!(keys(&store), ["env-a:t1", "env-a:t2"]);
}

/// The link alone answered, without its MC, before the cache: the shell's
/// own kept rows preview, and the link's MC stays gone.
#[test]
fn a_links_empty_snapshot_before_the_cache_keeps_its_mc_gone() {
    let dir = tempfile::tempdir().unwrap();
    {
        let mut store = cached(dir.path());
        store.open(ORIGIN);
        store.add_link("studio");
        store.apply(&snapshot());
        store.apply_from(&studio_snapshot(), &Client::Link("studio".into()));
    }
    let mut store = cached(dir.path());
    store.open(ORIGIN);
    store.add_link("studio");
    let empty = frame(json!({"t": "shell", "mcs": [], "rows": []}));
    store.apply_from(&empty, &Client::Link("studio".into()));
    assert!(kept(&mut store).changed);
    assert!(store.previewing() && !store.synchronized());
    assert_eq!(keys(&store), ["env-a:t1", "env-a:t2"]);
    assert_eq!(store.link_of("mc-s"), None);
}

#[test]
fn a_link_that_answered_before_the_first_open_subscribes_again() {
    let engine = ljos::App::new("test")
        .register(crate::register)
        .build_engine();
    let own: Rc<dyn Mc> = Rc::new(Recorder::default());
    install(&engine, &own, None);
    let link = Rc::new(Recorder::default());
    add_link(&engine, "studio", link.clone());
    assert_eq!(*link.live.borrow(), [1]);
    get(&engine)
        .unwrap()
        .borrow_mut()
        .apply_from(&studio_snapshot(), &Client::Link("studio".into()));
    // Opening lets go of the link's rows, so it lists them anew.
    open(&engine, "ws://a");
    assert_eq!(*link.live.borrow(), [2]);
}

fn titles(store: &ShellStore) -> Vec<String> {
    let mut titles: Vec<String> = store.threads().iter().map(|t| t.title.clone()).collect();
    titles.sort();
    titles
}

#[test]
fn the_thread_list_is_built_once_per_change_of_the_rows() {
    let dir = tempfile::tempdir().unwrap();
    {
        let mut store = cached(dir.path());
        store.open(ORIGIN);
        store.apply(&snapshot());
    }
    // The rows the cache kept are held once it answers.
    let mut store = cached(dir.path());
    store.open(ORIGIN);
    assert!(titles(&store).is_empty());
    kept(&mut store);
    assert_eq!(titles(&store), ["t1", "t2"]);

    store.apply(&snapshot());
    // Between changes every reader shares one list.
    assert!(Rc::ptr_eq(&store.threads(), &store.threads()));

    // A frame: the renamed thread shows its new title.
    let mut renamed = thread("t1");
    renamed["title"] = json!("Renamed");
    store.apply(&frame(json!({
        "t": "shell.rows", "mc": "mc-a", "epoch": "e1", "rev": 5,
        "rows": [["t1", "thread", renamed]],
    })));
    assert_eq!(titles(&store), ["Renamed", "t2"]);

    // The machine leaves, taking its threads.
    store.apply(&frame(
        json!({"t": "shell.mc", "mc": "mc-a", "removed": true}),
    ));
    assert!(titles(&store).is_empty());
    store.apply(&snapshot());
    assert_eq!(titles(&store), ["t1", "t2"]);

    // A link that is forgotten takes its MC's threads.
    store.add_link("studio");
    store.apply_from(&studio_snapshot(), &Client::Link("studio".into()));
    let listed = store.threads().len();
    assert!(store.remove_link("studio", true));
    assert!(store.threads().len() < listed);

    // Another MC's rows go when the store is opened there.
    store.open("http://10.0.0.2:3773");
    assert!(titles(&store).is_empty());
    store.open(ORIGIN);
    store.apply(&snapshot());
    assert_eq!(titles(&store), ["t1", "t2"]);

    // Cleared, nothing is listed.
    store.clear(|_| {});
    kept(&mut store);
    assert!(titles(&store).is_empty());
}

/// An MC that keeps the store's `shell` subscription, so a test hands it
/// frames as the MC's deliveries would.
#[derive(Default)]
struct Feeder {
    on_frame: RefCell<Option<crate::mc::OnFrame>>,
}

impl Feeder {
    fn send(&self, engine: &Engine, frame: &Frame) {
        let mut on_frame = self.on_frame.borrow_mut();
        (on_frame.as_mut().expect("subscribed"))(engine, frame);
    }
}

impl Mc for Feeder {
    fn is_ready(&self) -> bool {
        true
    }
    fn environment(&self) -> String {
        "env-a".into()
    }
    fn call(&self, _: &str, _: &str, _: crate::json::Json, _: crate::mc::Reply) {}
    fn subscribe(
        &self,
        _: crate::json::Json,
        on_frame: crate::mc::OnFrame,
        _: Option<crate::mc::Resume>,
    ) -> SubId {
        *self.on_frame.borrow_mut() = Some(on_frame);
        SubId(1)
    }
    fn unsubscribe(&self, _: SubId) {}
    fn more(&self, _: SubId, _: u32) {}
    fn on_ready_changed(&self, _: crate::mc::OnReady) {}
}

/// A store fed by a [`Feeder`], and how many times its change listener ran
/// with the thread count it saw each time.
fn fed() -> (Engine, Rc<Feeder>, Rc<RefCell<Vec<usize>>>) {
    let engine = ljos::App::new("test")
        .register(crate::register)
        .build_engine();
    let feeder = Rc::new(Feeder::default());
    let own: Rc<dyn Mc> = feeder.clone();
    install(&engine, &own, None);
    let heard = Rc::new(RefCell::new(Vec::new()));
    let seen = heard.clone();
    on_changed(&engine, move |engine| {
        seen.borrow_mut()
            .push(with(engine, |s: &ShellStore| s.threads().len()));
    });
    (engine, feeder, heard)
}

/// The thread `t{n}` put at revision `rev`.
fn put(n: usize, rev: usize) -> Frame {
    frame(json!({
        "t": "shell.rows", "mc": "mc-a", "epoch": "e1", "rev": rev,
        "rows": [[format!("t{n}"), "thread", thread(&format!("t{n}"))]],
    }))
}

#[test]
fn frames_delivered_in_one_run_tell_each_listener_once() {
    let (engine, feeder, heard) = fed();
    // Outside a run, as before: once per frame that changed something.
    feeder.send(&engine, &snapshot());
    assert_eq!(*heard.borrow(), [2]);
    heard.borrow_mut().clear();

    // Fifty frames in one of the MC's runs: one call, after the last.
    batched(&engine, || {
        for n in 0..50 {
            feeder.send(&engine, &put(n + 10, n + 5));
        }
        assert!(heard.borrow().is_empty(), "held until the run ends");
    });
    assert_eq!(*heard.borrow(), [52]);

    // A run whose frames changed nothing tells nobody.
    heard.borrow_mut().clear();
    batched(&engine, || {
        for _ in 0..5 {
            feeder.send(&engine, &frame(json!({"t": "unknown"})));
        }
    });
    assert!(heard.borrow().is_empty());
}

#[test]
fn a_run_that_panics_does_not_mute_the_listeners() {
    let (engine, feeder, heard) = fed();
    let run = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        batched(&engine, || {
            feeder.send(&engine, &snapshot());
            panic!("a handler failed");
        })
    }));
    assert!(run.is_err());
    // The hold let go: the next frame tells at once, with what was held.
    feeder.send(&engine, &put(9, 5));
    assert_eq!(*heard.borrow(), [3]);
}

#[test]
fn a_change_made_during_a_run_tells_what_the_run_held_with_it() {
    let (engine, feeder, heard) = fed();
    let origins = Rc::new(Cell::new(0));
    let seen = origins.clone();
    on_origin_changed(&engine, move |_| seen.set(seen.get() + 1));
    open(&engine, ORIGIN);
    batched(&engine, || {
        feeder.send(&engine, &snapshot());
        // Opening at another MC tells at once, origin first, and with it
        // the frame held.
        open(&engine, "http://10.0.0.2:3773");
        assert_eq!(heard.borrow().len(), 1);
        assert_eq!(origins.get(), 1);
        feeder.send(&engine, &snapshot());
    });
    // The frame after the open is told once the run ends.
    assert_eq!(*heard.borrow(), [0, 2]);
    assert_eq!(origins.get(), 1);
}

/// A frame that puts a new thread when `changes`, else one that changes
/// nothing.
fn send(engine: &Engine, feeder: &Feeder, rev: &mut usize, changes: bool) {
    if changes {
        feeder.send(engine, &put(*rev + 10, *rev));
        *rev += 1;
    } else {
        feeder.send(engine, &frame(json!({"t": "unknown"})));
    }
}

proptest::proptest! {
    /// Any mix of runs and lone frames: each listener hears of every run
    /// that changed the store once, and of every lone frame that did, and
    /// each time sees everything applied so far.
    #[test]
    fn listeners_hear_once_per_run_and_see_every_frame(
        runs in proptest::collection::vec(
            (proptest::bool::ANY, proptest::collection::vec(proptest::bool::ANY, 0..6)),
            0..12,
        ),
    ) {
        let (engine, feeder, heard) = fed();
        feeder.send(&engine, &snapshot());
        heard.borrow_mut().clear();
        let (mut rev, mut expected) = (5, Vec::new());
        let threads = |engine: &Engine| with(engine, |s: &ShellStore| s.threads().len());
        for (in_run, frames) in runs {
            if in_run {
                batched(&engine, || {
                    for changes in &frames {
                        send(&engine, &feeder, &mut rev, *changes);
                    }
                });
                if frames.iter().any(|c| *c) {
                    expected.push(threads(&engine));
                }
            } else {
                for changes in frames {
                    send(&engine, &feeder, &mut rev, changes);
                    if changes {
                        expected.push(threads(&engine));
                    }
                }
            }
        }
        proptest::prop_assert_eq!(&*heard.borrow(), &expected);
    }
}
