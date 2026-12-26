//! `mcPlugins`: the plugins each environment's MC runs, their files fetched
//! and kept by what they hold, and the singleton their UI parts talk through
//! (McPluginController.cpp, features/plugins/).

use std::cell::{Cell, RefCell};
use std::path::PathBuf;
use std::rc::Rc;

use hal_c2_shell::Launch;
use hal_c2_shell::commands::Commands;
use hal_c2_shell::controllers::mc_plugin::{
    McPluginsObject, keeps_unlisted, on_pages_changed, on_running_changed, pages, slot_ready,
};
use hal_c2_shell::json::{self, Json};
use hal_c2_shell::mc::McError;
use ljos::prelude::Value;
use serde_json::json;

use crate::Hub;
use crate::common::{call, compile, js_value};

const FILE: &str = "plugins.file";

fn cache_dir(test: &str) -> PathBuf {
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"))
        .join("hub-mc-plugin")
        .join(test);
    let _ = std::fs::remove_dir_all(&dir);
    dir
}

/// A hub over `env-1` ("Laptop") and `env-2` ("Server"), both online.
fn hub(test: &str) -> (Hub, PathBuf) {
    let dir = cache_dir(test);
    let hub = Hub::with(Launch {
        mc_origin: Some("http://127.0.0.1:1".into()),
        cache_dir: Some(dir.clone()),
        ..Launch::default()
    });
    cluster(&hub, true);
    (hub, dir.join("mc-plugins"))
}

pub(crate) fn cluster(hub: &Hub, server_online: bool) {
    let mc = |name: &str, environment: &str, label: &str, online: bool| {
        json!({"mc": name, "online": online, "epoch": "e", "rev": 1,
            "environment": {"environmentId": environment, "label": label}})
    };
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [mc("a", "env-1", "Laptop", true), mc("b", "env-2", "Server", server_online)], "rows": []}),
    );
}

pub(crate) fn state(hub: &Hub) -> Json {
    hub.published("mcPlugins")
}

pub(crate) fn plugins(hub: &Hub, environment: &str, list: Vec<Json>) {
    hub.mc.frame(
        &hub.engine,
        "plugins",
        environment,
        json!({"t": "plugins", "plugins": list}),
    );
}

/// A running plugin with a page, a thread kind and a slot.
fn reviews(revision: &str) -> Json {
    json!({
        "id": "reviews", "name": "Reviews", "revision": revision, "status": "running",
        "icon": "icon.svg",
        "contributes": {
            "pages": [{"id": "inbox", "title": "Inbox", "icon": "inbox", "qml": "Inbox.qml"}],
            "threadKinds": [{"kind": "review", "label": "Review", "rowMark": "Mark.qml", "header": "Header.qml"}],
            "slots": [{"slot": "composer", "qml": "Slot.qml", "order": 2}],
        },
    })
}

pub(crate) fn asked(hub: &Hub, environment: &str) -> Vec<String> {
    hub.mc
        .calls
        .borrow()
        .iter()
        .filter(|(e, m, _)| e == environment && m == FILE)
        .map(|(_, _, input)| input["path"].as_str().unwrap().to_owned())
        .collect()
}

/// Answers the oldest `plugins.file` of `path` on `environment` not answered
/// yet; false when there is none.
pub(crate) fn serve(
    hub: &Hub,
    environment: &str,
    path: &str,
    revision: &str,
    content: &str,
) -> bool {
    let total = hub.mc.calls.borrow().len();
    (0..total).any(|i| {
        let wanted = {
            let calls = hub.mc.calls.borrow();
            calls[i].0 == environment && calls[i].1 == FILE && calls[i].2["path"] == path
        };
        wanted
            && hub.mc.reply(
                &hub.engine,
                i,
                Ok(json!({"revision": revision, "encoding": "utf8", "content": content})),
            )
    })
}

fn serve_all(hub: &Hub, environment: &str, revision: &str) {
    for path in asked(hub, environment) {
        serve(hub, environment, &path, revision, &format!("// {path}"));
    }
}

/// The files the page at `at` is of, from its key.
fn digest(hub: &Hub, at: usize) -> String {
    let key = state(hub)["pages"][at]["key"].as_str().unwrap().to_owned();
    key.split_once('@').expect("a page's key").1.to_owned()
}

fn toast_titles(hub: &Hub) -> Vec<String> {
    hub.published("toasts")["items"]
        .as_array()
        .unwrap()
        .iter()
        .map(|i| i["title"].as_str().unwrap().to_owned())
        .collect()
}

fn last(hub: &Hub, method: &str) -> (String, Json) {
    hub.mc
        .calls
        .borrow()
        .iter()
        .rev()
        .find(|c| c.1 == method)
        .map(|c| (c.0.clone(), c.2.clone()))
        .unwrap_or_else(|| panic!("{method} was not called"))
}

fn count(hub: &Hub, method: &str) -> usize {
    hub.mc.methods().iter().filter(|m| *m == method).count()
}

#[test]
fn every_online_environment_is_followed_and_one_that_goes_offline_takes_its_plugins() {
    let (hub, _) = hub("follow");
    let shapes: Vec<Json> = hub
        .mc
        .subscriptions()
        .into_iter()
        .map(|(_, s)| s)
        .filter(|s| s["type"] == "plugins")
        .collect();
    assert_eq!(shapes.len(), 2);
    plugins(
        &hub,
        "env-1",
        vec![json!({"id": "a", "revision": "1", "status": "stopped"})],
    );
    plugins(
        &hub,
        "env-2",
        vec![json!({"id": "b", "revision": "1", "status": "stopped"})],
    );
    let ids = |hub: &Hub| -> Vec<String> {
        state(hub)["environments"]
            .as_array()
            .unwrap()
            .iter()
            .map(|e| e["id"].as_str().unwrap().to_owned())
            .collect()
    };
    assert_eq!(ids(&hub), ["env-1", "env-2"]);
    assert_eq!(state(&hub)["environments"][1]["label"], "Server");

    cluster(&hub, false);
    assert_eq!(ids(&hub), ["env-1"]);
    let followed = hub
        .mc
        .subscriptions()
        .into_iter()
        .filter(|(_, s)| s["type"] == "plugins")
        .count();
    assert_eq!(followed, 1);
}

#[test]
fn a_page_shows_once_all_the_files_of_its_plugin_have_come_and_they_are_kept() {
    let (hub, cache) = hub("files");
    plugins(&hub, "env-1", vec![reviews("r1")]);
    let mut paths = asked(&hub, "env-1");
    paths.sort();
    assert_eq!(
        paths,
        [
            "Header.qml",
            "Inbox.qml",
            "Mark.qml",
            "Slot.qml",
            "icon.svg"
        ]
    );
    assert_eq!(state(&hub)["pages"][0]["url"], "", "on its way");
    assert_eq!(state(&hub)["slots"], json!([]));

    assert!(serve(&hub, "env-1", "Inbox.qml", "r1", "Item {}"));
    assert_eq!(
        state(&hub)["pages"][0]["url"],
        "",
        "none shows until all have come"
    );
    for path in ["Header.qml", "Mark.qml", "Slot.qml", "icon.svg"] {
        serve(&hub, "env-1", path, "r1", "x");
    }
    let shown = state(&hub);
    let page = &shown["pages"][0];
    let of = digest(&hub, 0);
    assert_eq!(of.len(), 64, "{of}");
    assert_eq!(page["key"], format!("reviews/inbox@{of}"));
    assert_eq!(page["title"], "Inbox");
    assert_eq!(page["pluginName"], "Reviews");
    assert_eq!(page["environments"], json!(["env-1"]));
    let kept = cache.join(&of).join("reviews/Inbox.qml");
    assert_eq!(std::fs::read_to_string(&kept).unwrap(), "Item {}");
    assert_eq!(page["url"], format!("file://{}", kept.display()));
    assert_eq!(
        shown["environments"][0]["plugins"][0]["iconUrl"],
        format!(
            "file://{}",
            cache.join(&of).join("reviews/icon.svg").display()
        )
    );
    let kinds = &shown["threadKinds"]["env-1/reviews/review"];
    assert_eq!(kinds["label"], "Review");
    assert!(kinds["rowMark"].as_str().unwrap().ends_with("/Mark.qml"));
    assert_eq!(shown["slots"][0]["slot"], "composer");
    assert_eq!(shown["slots"][0]["order"], 2);
    assert_eq!(pages(&hub.engine).len(), 1);
}

/// Another machine that says it runs the same version of a plugin does not
/// get its files shown for this one's (hal-c2#1803).
#[test]
fn machines_that_report_one_revision_with_different_files_each_show_their_own_page() {
    let (hub, _) = hub("same-revision");
    plugins(&hub, "env-1", vec![reviews("r1")]);
    plugins(&hub, "env-2", vec![reviews("r1")]);
    for environment in ["env-1", "env-2"] {
        for path in asked(&hub, environment) {
            let content = format!("// {path} of {environment}");
            serve(&hub, environment, &path, "r1", &content);
        }
    }
    let shown = state(&hub);
    let pages = shown["pages"].as_array().unwrap();
    let served: Vec<(Json, String)> = pages
        .iter()
        .map(|page| {
            let file = page["url"].as_str().unwrap().trim_start_matches("file://");
            (
                page["environments"].clone(),
                std::fs::read_to_string(file).unwrap(),
            )
        })
        .collect();
    assert_eq!(
        served,
        [
            (json!(["env-1"]), "// Inbox.qml of env-1".to_owned()),
            (json!(["env-2"]), "// Inbox.qml of env-2".to_owned()),
        ]
    );
}

#[test]
fn a_page_in_ljos_is_kept_and_shown_by_its_own_name() {
    let (hub, cache) = hub("ljos");
    let mut plugin = reviews("r1");
    plugin["contributes"]["pages"][0]["qml"] = json!("Inbox.ljos");
    plugin["contributes"]["slots"][0]["qml"] = json!("Slot.ljos");
    plugins(&hub, "env-1", vec![plugin]);
    let mut paths = asked(&hub, "env-1");
    paths.sort();
    assert_eq!(
        paths,
        [
            "Header.qml",
            "Inbox.ljos",
            "Mark.qml",
            "Slot.ljos",
            "icon.svg"
        ]
    );
    serve(&hub, "env-1", "Inbox.ljos", "r1", "Item {}");
    for path in ["Header.qml", "Mark.qml", "Slot.ljos", "icon.svg"] {
        serve(&hub, "env-1", path, "r1", "x");
    }
    let shown = state(&hub);
    let kept = cache.join(digest(&hub, 0)).join("reviews/Inbox.ljos");
    assert_eq!(std::fs::read_to_string(&kept).unwrap(), "Item {}");
    assert_eq!(
        shown["pages"][0]["url"],
        format!("file://{}", kept.display())
    );
    assert!(
        shown["slots"][0]["url"]
            .as_str()
            .is_some_and(|url| url.ends_with("/reviews/Slot.ljos")),
        "{shown}"
    );
}

#[test]
fn a_file_is_not_asked_for_again_and_a_new_revision_replaces_the_old_ones_files() {
    let (hub, cache) = hub("revisions");
    plugins(&hub, "env-1", vec![reviews("r1")]);
    serve_all(&hub, "env-1", "r1");
    let asks = count(&hub, FILE);
    plugins(&hub, "env-1", vec![reviews("r1")]);
    assert_eq!(count(&hub, FILE), asks);
    let old = digest(&hub, 0);

    plugins(&hub, "env-1", vec![reviews("r2")]);
    assert_eq!(count(&hub, FILE), asks * 2);
    assert_eq!(
        state(&hub)["pages"][0]["url"],
        "",
        "the new version is loaded from its own files"
    );
    for path in asked(&hub, "env-1") {
        serve(&hub, "env-1", &path, "r2", &format!("// {path}, newer"));
    }
    let new = digest(&hub, 0);
    assert_ne!(new, old);
    assert!(!cache.join(&old).exists(), "the old version's files go");
    assert!(cache.join(&new).join("reviews/Inbox.qml").exists());
}

/// What disk holds is never shown for what the machine serves now: another
/// run asks for the files again.
#[test]
fn files_kept_by_another_run_are_asked_for_again() {
    let (hub, cache) = hub("kept");
    plugins(&hub, "env-1", vec![reviews("r1")]);
    serve_all(&hub, "env-1", "r1");
    let page = cache.join(digest(&hub, 0)).join("reviews/Inbox.qml");
    drop(hub);
    std::fs::write(&page, "// swapped").unwrap();

    let again = Hub::with(Launch {
        mc_origin: Some("http://127.0.0.1:1".into()),
        cache_dir: cache.parent().map(std::path::Path::to_path_buf),
        ..Launch::default()
    });
    cluster(&again, true);
    plugins(&again, "env-1", vec![reviews("r1")]);
    assert_eq!(asked(&again, "env-1").len(), 5);
    assert_eq!(state(&again)["pages"][0]["url"], "");
    serve_all(&again, "env-1", "r1");
    assert_eq!(tab_url(&again), format!("file://{}", page.display()));
    assert_eq!(std::fs::read_to_string(&page).unwrap(), "// Inbox.qml");
}

#[test]
fn a_late_answer_of_an_older_revision_is_ignored() {
    let (hub, _) = hub("late");
    plugins(&hub, "env-1", vec![reviews("r1")]);
    serve_all(&hub, "env-1", "r1");
    // An answer for a revision the plugin has left is not kept.
    plugins(&hub, "env-1", vec![reviews("r2")]);
    let stale = hub.mc.pending(FILE).unwrap();
    hub.mc.reply(
        &hub.engine,
        stale,
        Ok(json!({"revision": "r1", "encoding": "utf8", "content": "old"})),
    );
    assert_eq!(state(&hub)["pages"][0]["url"], "");
}

#[test]
fn a_file_that_cannot_be_fetched_says_why_and_stays_failed_until_the_plugin_changes() {
    let (hub, _) = hub("failed");
    plugins(&hub, "env-1", vec![reviews("r1")]);
    for path in ["Header.qml", "Mark.qml", "Slot.qml", "icon.svg"] {
        serve(&hub, "env-1", path, "r1", "x");
    }
    let index = hub.mc.pending(FILE).unwrap();
    hub.mc
        .reply(&hub.engine, index, Err(McError::new("No such file")));
    assert_eq!(state(&hub)["pages"][0]["error"], "No such file");
    let asks = count(&hub, FILE);
    plugins(&hub, "env-1", vec![reviews("r1")]);
    assert_eq!(
        count(&hub, FILE),
        asks,
        "the list's other news does not retry it"
    );
    assert_eq!(state(&hub)["pages"][0]["error"], "No such file");
}

/// The Theme editor as the MC lists it: running, its editor in the window's
/// overlays slot.
fn theme_editor() -> Json {
    json!({
        "id": "theme-editor", "name": "Theme editor", "revision": "r1", "status": "running",
        "contributes": {"slots": [{"slot": "window.overlays", "qml": "ui/ThemeEditorOverlay.qml"}]},
    })
}

/// Whether the palette lists and runs the theme editor's toggle.
fn editor_offered(hub: &Hub) -> bool {
    hub.advance(0);
    Commands::of(&hub.engine)
        .rows()
        .into_iter()
        .find(|row| row.command == "themeEditor.toggle")
        .is_some_and(|row| row.listed && row.enabled)
}

#[test]
fn a_running_plugin_whose_part_did_not_load_says_why_and_a_restart_asks_again() {
    let (hub, _) = hub("restart-retries");
    plugins(&hub, "env-1", vec![theme_editor()]);
    let index = hub.mc.pending(FILE).unwrap();
    hub.mc
        .reply(&hub.engine, index, Err(McError::new("No such file")));
    assert!(!slot_ready(&hub.engine, "theme-editor", "window.overlays"));
    assert!(
        !editor_offered(&hub),
        "running is not enough: the editor is its part"
    );
    let shown = &state(&hub)["environments"][0]["plugins"][0];
    assert_eq!(shown["id"], "theme-editor");
    assert_eq!(shown["filesError"], "No such file");

    let asks = count(&hub, FILE);
    hub.dispatch(
        "mcPlugins.restart",
        json!({"environment": "env-1", "id": "theme-editor"}),
    );
    assert_eq!(last(&hub, "plugins.restart").1["id"], "theme-editor");
    assert_eq!(count(&hub, FILE), asks + 1, "the restart asks again");
    assert!(serve(
        &hub,
        "env-1",
        "ui/ThemeEditorOverlay.qml",
        "r1",
        "Item {}"
    ));
    assert!(slot_ready(&hub.engine, "theme-editor", "window.overlays"));
    assert!(editor_offered(&hub));
    assert_eq!(
        state(&hub)["environments"][0]["plugins"][0]["filesError"],
        ""
    );
}

#[test]
fn base64_files_are_decoded() {
    let (hub, cache) = hub("base64");
    plugins(
        &hub,
        "env-1",
        vec![json!({"id": "p", "revision": "1", "status": "stopped", "icon": "icon.png"})],
    );
    let index = hub.mc.pending(FILE).unwrap();
    hub.mc.reply(
        &hub.engine,
        index,
        Ok(json!({"revision": "1", "encoding": "base64", "content": "aGk="})),
    );
    let shown = state(&hub);
    let url = shown["environments"][0]["plugins"][0]["iconUrl"]
        .as_str()
        .unwrap();
    assert_eq!(
        std::fs::read(url.strip_prefix("file://").unwrap()).unwrap(),
        b"hi"
    );
    assert!(url.starts_with(&format!("file://{}/", cache.display())));
    assert!(url.ends_with("/p/icon.png"), "{url}");
}

#[test]
fn a_plugin_that_does_not_run_offers_no_pages_but_shows_its_icon() {
    let (hub, _) = hub("stopped");
    let mut stopped = reviews("r1");
    stopped["status"] = json!("stopped");
    plugins(&hub, "env-1", vec![stopped]);
    assert_eq!(asked(&hub, "env-1"), ["icon.svg"]);
    serve_all(&hub, "env-1", "r1");
    let shown = state(&hub);
    assert_eq!(shown["pages"], json!([]));
    assert_eq!(shown["threadKinds"], json!({}));
    assert_eq!(shown["slots"], json!([]));
    assert!(
        shown["environments"][0]["plugins"][0]["iconUrl"]
            .as_str()
            .unwrap()
            .ends_with("/icon.svg")
    );
}

#[test]
fn environments_with_the_same_files_share_a_tab_and_one_with_others_gets_its_own() {
    let (hub, _) = hub("tabs");
    plugins(&hub, "env-1", vec![reviews("r1")]);
    plugins(&hub, "env-2", vec![reviews("r1")]);
    serve_all(&hub, "env-1", "r1");
    serve_all(&hub, "env-2", "r1");
    let shown = state(&hub);
    assert_eq!(shown["pages"].as_array().unwrap().len(), 1);
    assert_eq!(shown["pages"][0]["environments"], json!(["env-1", "env-2"]));
    assert_eq!(shown["pages"][0]["title"], "Inbox");

    let titles = |hub: &Hub| -> Vec<String> {
        state(hub)["pages"]
            .as_array()
            .unwrap()
            .iter()
            .map(|p| p["title"].as_str().unwrap().to_owned())
            .collect()
    };
    // Another version is on its way to a tab of its own, unless its files
    // turn out to be the same.
    plugins(&hub, "env-2", vec![reviews("r2")]);
    assert_eq!(titles(&hub), ["Inbox · Laptop", "Inbox · Server"]);
    serve_all(&hub, "env-2", "r2");
    assert_eq!(titles(&hub), ["Inbox"]);

    plugins(&hub, "env-2", vec![reviews("r3")]);
    for path in asked(&hub, "env-2") {
        serve(&hub, "env-2", &path, "r3", &format!("// {path}, newer"));
    }
    assert_eq!(titles(&hub), ["Inbox · Laptop", "Inbox · Server"]);
}

/// Two machines that call the same files by other parts of the plugin, or by
/// another name, do not share them.
#[test]
fn the_same_bytes_in_other_roles_are_not_the_same_page() {
    let (hub, _) = hub("roles");
    let mut other = reviews("r1");
    other["contributes"]["pages"][0]["title"] = json!("Yours");
    plugins(&hub, "env-1", vec![reviews("r1")]);
    plugins(&hub, "env-2", vec![other]);
    serve_all(&hub, "env-1", "r1");
    serve_all(&hub, "env-2", "r1");
    let shown = state(&hub);
    assert_eq!(shown["pages"][0]["title"], "Inbox · Laptop");
    assert_eq!(shown["pages"][1]["title"], "Yours · Server");
    assert_ne!(shown["pages"][0]["url"], shown["pages"][1]["url"]);
}

/// The url the tab of `reviews`' inbox shows, empty while none is ready.
fn tab_url(hub: &Hub) -> String {
    state(hub)["pages"][0]["url"]
        .as_str()
        .unwrap_or_default()
        .to_owned()
}

/// Two machines serve the same files: one page, made when the first of them
/// has come, that the other joins and either may leave.
#[test]
fn a_tab_stays_while_any_machine_serves_its_files() {
    for (first, second) in [("env-1", "env-2"), ("env-2", "env-1")] {
        let (hub, _) = hub(&format!("tab-stays-{first}"));
        plugins(&hub, "env-1", vec![reviews("r1")]);
        plugins(&hub, "env-2", vec![reviews("r1")]);
        assert_eq!(tab_url(&hub), "", "nothing is ready");
        assert_eq!(state(&hub)["pages"].as_array().unwrap().len(), 1);
        serve_all(&hub, first, "r1");
        let shown = tab_url(&hub);
        assert_ne!(shown, "");
        assert_eq!(state(&hub)["pages"].as_array().unwrap().len(), 1);
        assert_eq!(state(&hub)["pages"][0]["environments"], json!([first]));
        serve_all(&hub, second, "r1");
        assert_eq!(tab_url(&hub), shown, "{second} leaves the tab alone");
        assert_eq!(
            state(&hub)["pages"][0]["environments"],
            json!(["env-1", "env-2"])
        );
        cluster(&hub, false);
        assert_eq!(tab_url(&hub), shown);
        assert_eq!(state(&hub)["pages"][0]["environments"], json!(["env-1"]));
    }
}

/// A machine that is back may have changed its files without saying so. Its
/// open page stays while they are fetched, and moves when they have changed.
#[test]
fn a_machine_that_is_back_with_other_files_under_the_same_revision_is_noticed() {
    let (hub, _) = hub("changed");
    plugins(&hub, "env-1", vec![reviews("r1")]);
    plugins(&hub, "env-2", vec![reviews("r1")]);
    serve_all(&hub, "env-1", "r1");
    serve_all(&hub, "env-2", "r1");
    let shared = tab_url(&hub);
    let asks = asked(&hub, "env-2").len();

    // The own MC's connection dropped and is back; the lists come again.
    cluster(&hub, true);
    hub.advance(0);
    assert_eq!(asked(&hub, "env-2").len(), asks * 2, "asked again");
    plugins(&hub, "env-1", vec![reviews("r1")]);
    plugins(&hub, "env-2", vec![reviews("r1")]);
    assert_eq!(asked(&hub, "env-2").len(), asks * 2, "but once");
    assert_eq!(tab_url(&hub), shared, "the open page stays");
    serve_all(&hub, "env-1", "r1");
    assert_eq!(
        state(&hub)["pages"][0]["environments"],
        json!(["env-1", "env-2"])
    );
    for path in asked(&hub, "env-2") {
        serve(&hub, "env-2", &path, "r1", "// changed");
    }
    let shown = state(&hub);
    assert_eq!(shown["pages"][0]["environments"], json!(["env-1"]));
    assert_eq!(shown["pages"][0]["url"], shared);
    assert_eq!(shown["pages"][1]["environments"], json!(["env-2"]));
    let own = shown["pages"][1]["url"].as_str().unwrap();
    assert_eq!(
        std::fs::read_to_string(own.trim_start_matches("file://")).unwrap(),
        "// changed"
    );
}

/// Every machine is shown the files it served itself, whatever the others say
/// of theirs (hal-c2#1803).
mod files_prop {
    use super::*;
    use proptest::prelude::*;

    const NAMES: [&str; 2] = ["env-1", "env-2"];
    const PATHS: [&str; 2] = ["Inbox.qml", "Slot.qml"];

    #[derive(Clone, Copy, Debug)]
    enum Move {
        /// The machine lists its plugin at this revision.
        Announce(usize, u8),
        /// It answers the oldest file it still owes, as it has it now.
        Serve(usize),
        /// Its files change, and it does not say so.
        Change(usize, u8),
        /// The own MC's connection drops and is back.
        Blip,
        /// The second machine goes offline, or comes back.
        Leave,
        Return,
    }

    fn moves() -> impl Strategy<Value = Move> {
        prop_oneof![
            3 => (0..2usize, 1..3u8).prop_map(|(at, r)| Move::Announce(at, r)),
            8 => (0..2usize).prop_map(Move::Serve),
            2 => (0..2usize, 0..2u8).prop_map(|(at, v)| Move::Change(at, v)),
            1 => Just(Move::Blip),
            1 => Just(Move::Leave),
            1 => Just(Move::Return),
        ]
    }

    fn plugin(revision: u8) -> Json {
        json!({
            "id": "reviews", "name": "Reviews", "revision": format!("r{revision}"),
            "status": "running",
            "contributes": {
                "pages": [{"id": "inbox", "title": "Inbox", "qml": PATHS[0]}],
                "slots": [{"slot": "composer", "qml": PATHS[1]}],
            },
        })
    }

    /// What is true of a machine.
    #[derive(Default)]
    struct Machine {
        away: bool,
        /// The files it has now.
        variant: u8,
        /// The revision it is listed at, while the client knows it.
        listed: Option<u8>,
        /// The calls it still owes an answer to.
        owes: Vec<usize>,
        /// What it answered of the fetch that is on its way.
        came: Vec<u8>,
        /// What it answered of the last whole one at the listed revision.
        whole: Option<Vec<u8>>,
    }

    struct Run {
        hub: Hub,
        machines: [Machine; 2],
        seen: usize,
    }

    impl Run {
        fn new() -> Self {
            Run {
                hub: hub("files-prop").0,
                machines: Default::default(),
                seen: 0,
            }
        }

        fn step(&mut self, step: Move) -> bool {
            // Whether each machine has to be asked for its files again.
            let mut again = [false; 2];
            match step {
                Move::Announce(at, revision) if !self.machines[at].away => {
                    let machine = &mut self.machines[at];
                    again[at] = machine.listed != Some(revision);
                    if again[at] {
                        machine.whole = None;
                    }
                    machine.listed = Some(revision);
                    plugins(&self.hub, NAMES[at], vec![plugin(revision)]);
                }
                Move::Serve(at) if !self.machines[at].owes.is_empty() => {
                    let machine = &mut self.machines[at];
                    let call = machine.owes.remove(0);
                    machine.came.push(machine.variant);
                    if machine.owes.is_empty() {
                        machine.whole = Some(machine.came.clone());
                    }
                    let path = self.hub.mc.calls.borrow()[call].2["path"].clone();
                    let content = format!("// {} {}", path.as_str().unwrap(), machine.variant);
                    let revision = format!("r{}", machine.listed.unwrap());
                    self.hub.mc.reply(
                        &self.hub.engine,
                        call,
                        Ok(json!({"revision": revision, "encoding": "utf8", "content": content})),
                    );
                }
                Move::Change(at, variant) => {
                    self.machines[at].variant = variant;
                    return true;
                }
                Move::Blip => {
                    cluster(&self.hub, !self.machines[1].away);
                    again = [0, 1].map(|at| self.machines[at].listed.is_some());
                }
                Move::Leave if !self.machines[1].away => {
                    cluster(&self.hub, false);
                    again[0] = self.machines[0].listed.is_some();
                    self.machines[1] = Machine {
                        away: true,
                        variant: self.machines[1].variant,
                        ..Machine::default()
                    };
                }
                Move::Return if self.machines[1].away => {
                    cluster(&self.hub, true);
                    again[0] = self.machines[0].listed.is_some();
                    self.machines[1].away = false;
                }
                _ => return true,
            }
            self.hub.advance(0);
            let calls = self.hub.mc.calls.borrow();
            let mut right = true;
            for (at, name) in NAMES.iter().enumerate() {
                let asked: Vec<usize> = (self.seen..calls.len())
                    .filter(|&i| calls[i].0 == *name && calls[i].1 == FILE)
                    .collect();
                right &= asked.len() == if again[at] { PATHS.len() } else { 0 };
                if again[at] {
                    self.machines[at].owes = asked;
                    self.machines[at].came.clear();
                }
            }
            self.seen = calls.len();
            right
        }

        /// The files the client shows each machine's page and slot from.
        fn shown(&self) -> Result<[Option<Vec<u8>>; 2], TestCaseError> {
            let state = state(&self.hub);
            let read = |url: &Json| -> String {
                let url = url.as_str().unwrap_or_default();
                std::fs::read_to_string(url.trim_start_matches("file://")).unwrap_or_default()
            };
            let mut shown = [None, None];
            for page in state["pages"].as_array().unwrap() {
                if page["url"] == "" {
                    continue;
                }
                for environment in page["environments"].as_array().unwrap() {
                    let at = NAMES.iter().position(|name| environment == name).unwrap();
                    let slot = state["slots"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .find(|slot| slot["environment"] == *environment)
                        .map(|slot| read(&slot["url"]))
                        .unwrap_or_default();
                    let of = |text: String| text.chars().last().map_or(9, |c| c as u8 - b'0');
                    prop_assert!(shown[at].is_none(), "{} has two pages", NAMES[at]);
                    shown[at] = Some(vec![of(read(&page["url"])), of(slot)]);
                }
            }
            Ok(shown)
        }
    }

    proptest! {
        #![proptest_config(ProptestConfig::with_cases(48))]

        #[test]
        fn each_machine_is_shown_the_files_it_served_and_shares_them_with_its_equals(
            steps in proptest::collection::vec(moves(), 1..40),
        ) {
            let mut run = Run::new();
            for step in steps {
                prop_assert!(run.step(step), "asked for the wrong files after {:?}", step);
                let whole = [0, 1].map(|at| run.machines[at].whole.clone());
                prop_assert_eq!(&run.shown()?, &whole, "after {:?}", step);
                let ready = whole.iter().flatten().count();
                let tabs = if ready == 2 && whole[0] != whole[1] { 2 } else { ready.min(1) };
                let state = state(&run.hub);
                let open = state["pages"].as_array().unwrap().iter().filter(|p| p["url"] != "");
                prop_assert_eq!(open.count(), tabs, "after {:?}", step);
            }
        }
    }
}

#[test]
fn what_the_window_keeps_out_of_the_sidebar_follows_what_runs() {
    let (hub, _) = hub("unlisted");
    let changes = Rc::new(Cell::new(0));
    let seen = changes.clone();
    on_running_changed(&hub.engine, move |_| seen.set(seen.get() + 1));
    let moved = Rc::new(Cell::new(0));
    let seen = moved.clone();
    on_pages_changed(&hub.engine, move |_| seen.set(seen.get() + 1));
    assert!(
        keeps_unlisted(&hub.engine, "env-1", "reviews"),
        "until its plugins are known"
    );

    plugins(&hub, "env-1", vec![reviews("r1")]);
    hub.advance(0);
    assert_eq!(changes.get(), 1);
    assert!(keeps_unlisted(&hub.engine, "env-1", "reviews"));
    assert!(
        !keeps_unlisted(&hub.engine, "env-1", "other"),
        "a plugin that is not running lists its threads"
    );

    let mut stopped = reviews("r1");
    stopped["status"] = json!("stopped");
    plugins(&hub, "env-1", vec![stopped]);
    hub.advance(0);
    assert_eq!(changes.get(), 2);
    assert!(!keeps_unlisted(&hub.engine, "env-1", "reviews"));
    assert!(moved.get() >= 1);
}

/// The titles the sidebar lists, in order.
fn sidebar_titles(hub: &Hub) -> Vec<String> {
    let state = hub.published("sidebar");
    ["pinned", "active", "snoozed", "settled"]
        .iter()
        .flat_map(|section| state[section].as_array().cloned().unwrap_or_default())
        .map(|row| row["title"].as_str().unwrap_or("").to_owned())
        .collect()
}

#[test]
fn the_sidebar_lists_a_plugins_unlisted_thread_once_it_stops() {
    let (hub, _) = hub("sidebar");
    const AT: &str = "2026-09-23T09:00:00Z";
    let thread = |id: &str, plugin: Json| {
        json!(["a", id, "thread", {"id": id, "projectId": "p1", "title": id,
            "createdAt": AT, "updatedAt": AT, "plugin": plugin}])
    };
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [{"mc": "a", "online": true, "epoch": "e", "rev": 1,
                "environment": {"environmentId": "env-1", "label": "Laptop"}}],
            "rows": [
                ["a", "p1", "project", {"id": "p1", "title": "P", "workspaceRoot": "/w/p", "createdAt": AT, "updatedAt": AT}],
                thread("plain", Json::Null),
                thread("review", json!({"id": "reviews", "kind": "review", "listed": false})),
            ]}),
    );
    hub.advance(0);
    assert_eq!(
        sidebar_titles(&hub),
        ["plain"],
        "until its plugins are known"
    );
    plugins(&hub, "env-1", vec![reviews("r1")]);
    hub.advance(0);
    assert_eq!(sidebar_titles(&hub), ["plain"]);

    let mut stopped = reviews("r1");
    stopped["status"] = json!("stopped");
    plugins(&hub, "env-1", vec![stopped]);
    hub.advance(0);
    let mut titles = sidebar_titles(&hub);
    titles.sort();
    assert_eq!(titles, ["plain", "review"]);
}

#[test]
fn enabling_a_plugin_with_sandboxed_nodes_says_where_they_run() {
    let (hub, _) = hub("enable-sandboxed");
    plugins(
        &hub,
        "env-1",
        vec![json!({
            "id": "budget", "name": "Budget", "revision": "1", "status": "stopped",
            "runsCode": false, "sandboxed": true, "permissions": [],
        })],
    );
    hub.dispatch(
        "mcPlugins.enable",
        json!({"environment": "env-1", "id": "budget"}),
    );
    assert_eq!(count(&hub, "plugins.enable"), 0);
    let question = hub.published("confirmation");
    assert_eq!(
        question["description"],
        "Its nodes run in a sandbox on Laptop, with no network, home folder or environment."
    );
}

#[test]
fn enabling_asks_for_the_permissions_first_and_only_then_enables() {
    let (hub, _) = hub("enable");
    plugins(
        &hub,
        "env-1",
        vec![json!({
            "id": "reviews", "name": "Reviews", "revision": "1", "status": "stopped", "runsCode": true,
            "permissions": [{"id": "threads.read", "label": "Read threads", "reason": "to list them"}, {"id": "net", "label": "Use the network"}],
        })],
    );
    hub.dispatch(
        "mcPlugins.enable",
        json!({"environment": "env-1", "id": "reviews"}),
    );
    assert_eq!(count(&hub, "plugins.enable"), 0);
    let question = hub.published("confirmation");
    assert_eq!(question["title"], "Enable \"Reviews\"?");
    assert_eq!(
        question["description"],
        "It asks to:\n• Read threads: to list them\n• Use the network\nIt runs its own code inside the MC on Laptop."
    );

    hub.dispatch(
        "confirmation.answer",
        json!({"requestId": question["requestId"], "accepted": false}),
    );
    assert_eq!(count(&hub, "plugins.enable"), 0);

    hub.dispatch(
        "mcPlugins.enable",
        json!({"environment": "env-1", "id": "reviews"}),
    );
    let question = hub.published("confirmation");
    hub.dispatch(
        "confirmation.answer",
        json!({"requestId": question["requestId"], "accepted": true}),
    );
    let (environment, input) = last(&hub, "plugins.enable");
    assert_eq!(environment, "env-1");
    assert_eq!(
        input,
        json!({"id": "reviews", "acceptPermissions": ["threads.read", "net"]})
    );
    hub.mc.answer(
        &hub.engine,
        "plugins.enable",
        Err(McError::new("Needs a restart")),
    );
    assert_eq!(toast_titles(&hub), ["The plugin could not be enabled"]);
}

#[test]
fn a_plugin_that_wants_nothing_is_enabled_at_once_and_the_rest_are_plain_calls() {
    let (hub, _) = hub("plain");
    plugins(
        &hub,
        "env-2",
        vec![json!({"id": "quiet", "revision": "1", "status": "stopped"})],
    );
    hub.dispatch(
        "mcPlugins.enable",
        json!({"environment": "env-2", "id": "quiet"}),
    );
    assert_eq!(
        last(&hub, "plugins.enable"),
        (
            "env-2".into(),
            json!({"id": "quiet", "acceptPermissions": []})
        )
    );
    hub.dispatch(
        "mcPlugins.disable",
        json!({"environment": "env-2", "id": "quiet"}),
    );
    assert_eq!(
        last(&hub, "plugins.disable"),
        ("env-2".into(), json!({"id": "quiet"}))
    );
    hub.dispatch(
        "mcPlugins.restart",
        json!({"environment": "env-2", "id": "quiet"}),
    );
    assert_eq!(
        last(&hub, "plugins.restart"),
        ("env-2".into(), json!({"id": "quiet"}))
    );
    hub.dispatch("mcPlugins.rescan", json!({"environment": "env-2"}));
    assert_eq!(last(&hub, "plugins.rescan"), ("env-2".into(), json!({})));
    hub.mc.answer(
        &hub.engine,
        "plugins.restart",
        Err(McError::new("Not running")),
    );
    assert_eq!(toast_titles(&hub), ["The plugin could not be restarted"]);

    // Without an environment and a plugin, nothing is asked.
    let asks = hub.mc.calls.borrow().len();
    hub.dispatch("mcPlugins.disable", json!({"id": "quiet"}));
    hub.dispatch("mcPlugins.rescan", json!({}));
    assert_eq!(hub.mc.calls.borrow().len(), asks);
}

// -- The singleton -----------------------------------------------------------

type Answers = Rc<RefCell<Vec<(i64, Json, String)>>>;
type Published = Rc<RefCell<Vec<(i64, Json)>>>;

fn listen(hub: &Hub) -> (ljos::prelude::ObjectId, Answers, Published) {
    let obj = hub
        .engine
        .singleton::<McPluginsObject>()
        .expect("McPlugins");
    let (answers, published) = (Answers::default(), Published::default());
    let seen = answers.clone();
    hub.engine
        .connect_by_name(obj, "answered", move |engine, args| {
            seen.borrow_mut().push((
                args[0].to_number() as i64,
                json::from_value(engine, &args[1]),
                engine.to_js_string(&args[2]).to_string(),
            ));
        })
        .unwrap();
    let seen = published.clone();
    hub.engine
        .connect_by_name(obj, "published", move |engine, args| {
            seen.borrow_mut().push((
                args[0].to_number() as i64,
                json::from_value(engine, &args[1]),
            ));
        })
        .unwrap();
    (obj, answers, published)
}

fn strings(hub: &Hub, parts: &[&str]) -> Vec<Value> {
    parts
        .iter()
        .map(|p| js_value(&hub.engine, &format!("'{p}'")))
        .collect()
}

/// The user's own QML, which asks what it is told to: `McPlugins` tells who
/// asks by the script it is asked from.
fn user_part(hub: &Hub) -> ljos::prelude::ObjectId {
    const PART: &str = r#"
import QtQuick
import HalC2.Shell

QtObject {
    function call(environment, id, method, input) { return McPlugins.call(environment, id, method, input); }
    function saveSettings(environment, id, settings) { return McPlugins.saveSettings(environment, id, settings); }
    function watch(environment, id, topic) { return McPlugins.watch(environment, id, topic); }
    function unwatch(watch) { McPlugins.unwatch(watch); }
}
"#;
    hub.engine
        .set_component_source(compile(&[("UserPart", PART)], &[]));
    hal_c2_shell::bridge::Bridge::main(&hub.engine)
        .in_scope(&hub.engine, || {
            hub.engine.create_from_url("UserPart", None, Vec::new())
        })
        .expect("the part")
}

#[test]
fn a_ui_part_calls_its_plugin_and_hears_the_answer_or_the_refusal() {
    let (hub, _) = hub("call");
    let (_, answers, _) = listen(&hub);
    let obj = user_part(&hub);
    let mut args = strings(&hub, &["env-2", "reviews", "list"]);
    args.push(js_value(&hub.engine, "({ open: true })"));
    let first = call(&hub.engine, obj, "call", &args).to_number() as i64;
    assert_eq!(
        last(&hub, "plugins.call"),
        (
            "env-2".into(),
            json!({"id": "reviews", "method": "list", "input": {"open": true}})
        )
    );
    let second = call(&hub.engine, obj, "call", &args).to_number() as i64;
    assert_ne!(first, second);

    hub.mc
        .answer(&hub.engine, "plugins.call", Ok(json!({"rows": [1]})));
    hub.mc
        .answer(&hub.engine, "plugins.call", Err(McError::new("Nope")));
    let answers = answers.borrow();
    assert_eq!(answers[0], (first, json!({"rows": [1]}), String::new()));
    assert_eq!((answers[1].0, answers[1].2.as_str()), (second, "Nope"));

    let mut save = strings(&hub, &["env-1", "reviews"]);
    save.push(js_value(&hub.engine, "'not an object'"));
    call(&hub.engine, obj, "saveSettings", &save);
    assert_eq!(
        last(&hub, "plugins.saveSettings"),
        ("env-1".into(), json!({"id": "reviews", "settings": {}}))
    );
}

#[test]
fn watches_of_one_topic_share_a_subscription_and_a_later_one_is_given_the_last_value() {
    let (hub, _) = hub("watch");
    let (_, _, published) = listen(&hub);
    let obj = user_part(&hub);
    let topic = |hub: &Hub| {
        hub.mc
            .subscriptions()
            .into_iter()
            .filter(|(_, s)| s["type"] == "plugin")
            .count()
    };
    let args = strings(&hub, &["env-1", "reviews", "open"]);
    let first = call(&hub.engine, obj, "watch", &args).to_number() as i64;
    assert_eq!(topic(&hub), 1);
    let shape = hub
        .mc
        .subscriptions()
        .into_iter()
        .map(|(_, s)| s)
        .find(|s| s["type"] == "plugin")
        .unwrap();
    assert_eq!(
        shape,
        json!({"type": "plugin", "environment": "env-1", "id": "reviews", "topic": "open"})
    );

    hub.mc.frame(
        &hub.engine,
        "plugin",
        "env-1",
        json!({"t": "plugin", "value": {"n": 1}}),
    );
    assert_eq!(*published.borrow(), [(first, json!({"n": 1}))]);

    let second = call(&hub.engine, obj, "watch", &args).to_number() as i64;
    assert_eq!(topic(&hub), 1);
    hub.advance(0);
    assert_eq!(
        published.borrow().last().unwrap(),
        &(second, json!({"n": 1}))
    );

    // Another topic is its own subscription.
    call(
        &hub.engine,
        obj,
        "watch",
        &strings(&hub, &["env-1", "reviews", "closed"]),
    );
    assert_eq!(topic(&hub), 2);

    call(
        &hub.engine,
        obj,
        "unwatch",
        &[js_value(&hub.engine, &first.to_string())],
    );
    assert_eq!(topic(&hub), 2, "one still follows it");
    call(
        &hub.engine,
        obj,
        "unwatch",
        &[js_value(&hub.engine, &second.to_string())],
    );
    assert_eq!(topic(&hub), 1);
    // Unwatching what is not watched is nothing.
    call(
        &hub.engine,
        obj,
        "unwatch",
        &[js_value(&hub.engine, &second.to_string())],
    );
}
