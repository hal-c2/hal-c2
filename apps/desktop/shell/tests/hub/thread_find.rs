//! `threadFind` over an MC that is updated, or replaced by an older one,
//! while the find bar is open (features/threads/search.feature).

use std::cell::Cell;
use std::rc::Rc;

use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::commands::Commands;
use hal_c2_shell::controllers::thread_find::{COMMAND, TYPING};
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::McError;
use serde_json::json;

use crate::Hub;

const FIND: &str = "orchestration.searchThread";
const FINDS: &str = "Invalid find: the query must be 1 to 200 characters.";
const TOO_OLD: &str = "orchestration.searchThread is not served by this MC yet";

fn shell(hub: &Hub, frame: Json) {
    hub.mc.frame(&hub.engine, "shell", "", frame);
    hub.advance(0);
}

/// A window on thread t1 with the find bar open, whose MC said `look` when
/// the bar asked whether it finds.
fn bar(look: &str) -> Hub {
    let hub = Hub::clustered();
    hub.mc.set_ready(&hub.engine, true);
    shell(
        &hub,
        json!({"t": "shell", "mcs": [{"mc": "a", "online": true, "epoch": "e", "rev": 1,
                "environment": {"environmentId": "env-1", "label": "Laptop"}}],
            "rows": [["a", "p1", "project", {"id": "p1", "title": "P", "workspaceRoot": "/w"}],
                ["a", "t1", "thread", {"id": "t1", "projectId": "p1", "title": "T"}]]}),
    );
    hub.dispatch("thread.open", json!({"key": "env-1:t1"}));
    hub.advance(0);
    hub.dispatch("threadFind.open", Json::Null);
    answer(&hub, "", Err(look));
    hub
}

/// The queries of the searches the MC has not answered.
fn waiting(hub: &Hub) -> Vec<Json> {
    let calls = hub.mc.calls.borrow();
    (0..calls.len())
        .filter(|&i| calls[i].1 == FIND && hub.mc.is_pending(i))
        .map(|i| calls[i].2["query"].clone())
        .collect()
}

/// Answers the one search waiting, which is for `query`.
fn answer(hub: &Hub, query: &str, result: Result<Json, &str>) {
    assert_eq!(waiting(hub), [json!(query)]);
    hub.mc
        .answer(&hub.engine, FIND, result.map_err(McError::new));
    hub.advance(0);
}

fn type_text(hub: &Hub, text: &str) {
    hub.dispatch("threadFind.type", json!({"text": text}));
    hub.advance(TYPING.as_millis() as u64);
}

/// The MC goes, and comes back on a new connection.
fn reconnect(hub: &Hub) {
    for online in [false, true] {
        shell(hub, json!({"t": "shell.mc", "mc": "a", "online": online}));
    }
}

fn found() -> Json {
    json!({"snapshotSequence": 1, "totalMatches": 5, "activeIndex": 1,
        "match": {"entryId": "m1", "runId": null, "occurrence": 0}})
}

fn listed(hub: &Hub) -> bool {
    let rows = Commands::of(&hub.engine).rows();
    rows.iter().any(|row| row.command == COMMAND && row.listed)
}

#[test]
fn an_mc_updated_while_the_bar_is_open_finds_what_was_typed() {
    let hub = bar(TOO_OLD);
    type_text(&hub, "deploy");
    assert_eq!(hub.published("threadFind")["outdated"], true);
    assert_eq!(waiting(&hub), Vec::<Json>::new());
    assert!(!listed(&hub));

    reconnect(&hub);
    answer(&hub, "", Err(FINDS));
    assert_eq!(hub.published("threadFind")["outdated"], false);
    assert!(listed(&hub));
    answer(&hub, "deploy", Ok(found()));
    let bar = hub.published("threadFind");
    assert_eq!((&bar["index"], &bar["total"]), (&json!(2), &json!(5)));
    // And next works again.
    hub.dispatch("threadFind.next", Json::Null);
    assert_eq!(waiting(&hub), [json!("deploy")]);
}

#[test]
fn an_mc_that_comes_back_too_old_to_find_is_said_to_be() {
    let hub = bar(FINDS);
    type_text(&hub, "deploy");
    answer(&hub, "deploy", Ok(found()));
    assert_eq!(hub.published("threadFind")["outdated"], false);

    reconnect(&hub);
    answer(&hub, "", Err(TOO_OLD));
    assert_eq!(hub.published("threadFind")["outdated"], true);
    assert!(!listed(&hub));
    hub.dispatch("threadFind.next", Json::Null);
    assert_eq!(waiting(&hub), Vec::<Json>::new());

    // Updated again, the count is taken anew, from the match shown.
    reconnect(&hub);
    answer(&hub, "", Err(FINDS));
    answer(&hub, "deploy", Ok(found()));
    let bar = hub.published("threadFind");
    assert_eq!(
        (&bar["outdated"], &bar["error"]),
        (&json!(false), &json!(""))
    );
}

#[test]
fn a_search_an_old_mc_refuses_leaves_no_error_for_the_new_one() {
    let hub = bar("The connection was lost");
    type_text(&hub, "deploy");
    answer(&hub, "deploy", Err(TOO_OLD));
    assert_eq!(hub.published("threadFind")["outdated"], true);

    reconnect(&hub);
    let bar = hub.published("threadFind");
    assert_eq!(
        (&bar["outdated"], &bar["error"]),
        (&json!(false), &json!(""))
    );
}

#[test]
fn a_change_that_is_not_the_connections_is_nothing_to_the_bar() {
    let hub = bar(TOO_OLD);
    let published = Rc::new(Cell::new(0));
    let count = published.clone();
    Bridge::main(&hub.engine).watch(&hub.engine, "threadFind", move |_, _| {
        count.set(count.get() + 1);
    });
    for title in ["One", "Two"] {
        shell(
            &hub,
            json!({"t": "shell.rows", "mc": "a", "rows": [["t1", "thread",
                {"id": "t1", "projectId": "p1", "title": title}]]}),
        );
    }
    assert_eq!(waiting(&hub), Vec::<Json>::new());
    assert_eq!(published.get(), 0);
}
