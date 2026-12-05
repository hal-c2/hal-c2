//! What mobile-qt's `tst_DraftControllerProp` found about the drafts of a
//! machine that leaves the cluster (hal-c2#1589), each as the plain case
//! that shows it (ported from `tst_DraftControllerRegression`; the property
//! beside it is draft_cluster_parity_prop.rs).

use hal_c2_shell::controllers::drafts;
use hal_c2_shell::controllers::navigation::{Navigation, Route};
use hal_c2_shell::store;
use serde_json::json;

use crate::Hub;
use crate::page::{answer, count};

const LOCAL: &str = "env-1";
const BOX: &str = "id-b";
const AT: &str = "2026-09-23T09:00:00Z";
/// The machine's project is the most recent, so home lands on its draft.
const LATER: &str = "2026-09-24T09:00:00Z";
const WRITTEN: &str = "roll back the deploy";

fn project(mc: &str, id: &str, at: &str) -> serde_json::Value {
    json!([mc, id, "project", {"id": id, "title": id, "workspaceRoot": format!("/w/{id}"),
        "scripts": [], "createdAt": at, "updatedAt": at}])
}

/// This machine, the cluster open, and the machine `b` joined with a project.
fn joined() -> Hub {
    let hub = Hub::clustered();
    hub.mc.set_ready(&hub.engine, true);
    let mcs = json!([
        {"mc": "a", "online": true, "epoch": "e", "rev": 1,
            "environment": {"environmentId": LOCAL, "label": "Laptop"}},
    ]);
    let rows = [project("a", "shop", AT)];
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": mcs, "rows": rows}),
    );
    hub.dispatch("cluster.open", json!({}));
    hub.advance(0);
    let environment = json!({"t": "shell.environment", "mc": "b",
        "environment": {"environmentId": BOX, "label": "Build box"}});
    hub.mc.frame(&hub.engine, "shell", "", environment);
    hub.advance(0);
    let row = json!(project("b", "ops", LATER).as_array().unwrap()[1..]);
    let rows = json!({"t": "shell.rows", "mc": "b", "rows": [row]});
    hub.mc.frame(&hub.engine, "shell", "", rows);
    hub.advance(0);
    assert!(store::with(&hub.engine, |s| s
        .project("id-b:ops")
        .is_some()));
    hub
}

/// The machine went from the shell's rows: removed by any client.
fn box_goes(hub: &Hub) {
    let gone = json!({"t": "shell.mc", "mc": "b", "online": false, "removed": true});
    hub.mc.frame(&hub.engine, "shell", "", gone);
    hub.advance(0);
    assert!(!store::with(&hub.engine, |s| s.serves_environment(BOX)));
}

/// The texts of the drafts kept for the machine.
fn texts(hub: &Hub) -> Vec<String> {
    drafts::all(&hub.engine)
        .into_iter()
        .filter(|d| d.environment_id == BOX)
        .map(|d| d.text)
        .collect()
}

fn answer_removal(hub: &Hub) {
    answer(hub, LOCAL, "cluster.remove", Ok(json!({"members": []})));
    hub.advance(0);
}

/// The user's draft for the machine, written in and open in the window.
fn written(hub: &Hub) -> String {
    let id = drafts::start(&hub.engine, BOX, "ops").expect("a draft is started");
    drafts::set_text(&hub.engine, &id, WRITTEN);
    hub.advance(0);
    assert_eq!(hub.published("route")["draftId"], id.as_str());
    id
}

/// The MC answers the removal before it tells its shell subscribers the
/// machine went. Dropping the machine's draft on the answer took the window
/// home while the machine's project was still listed, and home lands on a
/// draft of the most recent project: a new, empty one for the machine being
/// removed, which nothing dropped once its rows went.
#[test]
fn a_removed_machine_keeps_no_draft_when_the_mc_answers_first() {
    let hub = joined();
    written(&hub);
    hub.dispatch("cluster.remove", json!({"id": BOX}));
    assert_eq!(count(&hub, "cluster.remove"), 1);
    answer_removal(&hub);
    // The draft goes. The window, home again, lands on an empty one for the
    // machine while its rows are still listed, and that goes with them.
    assert!(!texts(&hub).contains(&WRITTEN.to_owned()));

    box_goes(&hub);
    assert_eq!(texts(&hub), Vec::<String>::new());
}

/// The other way round, the machine gone before the answer: what was
/// written waits for the answer, which drops it.
#[test]
fn a_removed_machine_keeps_no_draft_when_it_goes_first() {
    let hub = joined();
    written(&hub);
    hub.dispatch("cluster.remove", json!({"id": BOX}));
    assert_eq!(count(&hub, "cluster.remove"), 1);
    box_goes(&hub);
    assert_eq!(texts(&hub), [WRITTEN]);
    answer_removal(&hub);
    assert_eq!(texts(&hub), Vec::<String>::new());
}

/// Removed from another client, the machine only goes from the shell's rows.
/// The window had landed on a draft of its project, the most recent, and the
/// draft stayed once the rows went.
#[test]
fn a_machine_removed_elsewhere_keeps_no_draft() {
    let hub = joined();
    hub.with_controller::<Navigation, _>(|n, e| n.open(e, Route::Home));
    hub.advance(0);
    assert_eq!(texts(&hub), [""]);

    box_goes(&hub);
    assert_eq!(texts(&hub), Vec::<String>::new());
}
