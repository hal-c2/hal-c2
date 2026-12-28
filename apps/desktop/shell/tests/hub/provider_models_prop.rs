//! A provider's models in Settings → Providers
//! (features/settings/providers-panel.feature): the list this device orders
//! and hides from, and the custom models saved on the environment, which the
//! MC answers later, refuses, or hears of from another client first.

use hal_c2_shell::controllers::settings::Settings;
use hal_c2_shell::json::Json;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::page::{READ, WRITE, count, failure, send_config, settle};
use crate::provider_settings::{card, opened, provider, stale};

const CODEX: &str = "codex";

fn models(hub: &Hub) -> Vec<Json> {
    card(hub, CODEX)["models"].as_array().unwrap().clone()
}

fn slug_of(model: &Json) -> String {
    model["slug"].as_str().unwrap().to_owned()
}

fn slugs(models: &[Json]) -> Vec<String> {
    models.iter().map(slug_of).collect()
}

fn act(hub: &Hub, command: &str, mut payload: Json) {
    payload["instanceId"] = json!(CODEX);
    hub.dispatch(&format!("providerSettings.{command}"), payload);
}

// ---- The order and the hidden ones -----------------------------------------

/// The models reported, in the provider's order; the last is a custom one.
const REPORTED: [&str; 6] = [
    "alpha-one",
    "beta-one",
    "alpha-two",
    "beta-two",
    "gamma",
    "mine",
];
const FILTERS: [&str; 4] = ["", "alpha", "-two", "nothing"];

#[derive(Clone, Debug)]
enum Arrange {
    Hide(usize, bool),
    HideAll(bool),
    Move(usize, i64),
    Filter(usize),
    /// The composer's picker stars or unstars a model on this device.
    Favorite(usize),
}

fn arrange() -> impl Strategy<Value = Arrange> {
    prop_oneof![
        3 => (0..REPORTED.len(), any::<bool>()).prop_map(|(m, on)| Arrange::Hide(m, on)),
        1 => any::<bool>().prop_map(Arrange::HideAll),
        5 => (0..REPORTED.len(), -2..3i64).prop_map(|(m, by)| Arrange::Move(m, by)),
        2 => (0..FILTERS.len()).prop_map(Arrange::Filter),
        2 => (0..REPORTED.len()).prop_map(Arrange::Favorite),
    ]
}

/// Favourites first, then the rest, then the hidden ones.
fn group(slug: &str, favorites: &[&str], hidden: &[&str]) -> u8 {
    if hidden.contains(&slug) {
        2
    } else {
        u8::from(!favorites.contains(&slug))
    }
}

// ---- The custom models -----------------------------------------------------

const TYPED: [&str; 4] = ["one", "two", "three", ""];

#[derive(Clone, Debug)]
enum Edit {
    Type(usize),
    /// The page adds what is typed.
    Add,
    Open(usize),
    Name(u8),
    Save,
    Remove(usize),
    Read,
    /// The oldest write is accepted or refused; a stale one always is.
    Write(bool),
    /// Another client saves this model with a name, if it is free.
    TheyAdd(usize),
}

fn edit() -> impl Strategy<Value = Edit> {
    let model = 0..TYPED.len() - 1;
    prop_oneof![
        4 => (0..TYPED.len()).prop_map(Edit::Type),
        4 => Just(Edit::Add),
        3 => model.clone().prop_map(Edit::Open),
        3 => (0..4u8).prop_map(Edit::Name),
        3 => Just(Edit::Save),
        1 => model.clone().prop_map(Edit::Remove),
        3 => Just(Edit::Read),
        5 => any::<bool>().prop_map(Edit::Write),
        1 => model.prop_map(Edit::TheyAdd),
    ]
}

/// The environment's document and its version.
struct Held {
    document: Json,
    version: i64,
}

impl Held {
    fn customs(&self) -> Vec<Json> {
        self.document["providerInstances"][CODEX]["config"]["customModels"]
            .as_array()
            .cloned()
            .unwrap_or_default()
    }

    fn custom(&self, slug: &str) -> Option<Json> {
        self.customs()
            .into_iter()
            .find(|m| m == slug || m["slug"] == slug)
    }

    fn say(&mut self, hub: &Hub, document: Json) {
        self.document = document.clone();
        self.version += 1;
        send_config(
            hub,
            json!({"settings": document, "providers": [provider(CODEX, CODEX)]}),
            self.version,
        );
    }

    fn answer(&mut self, hub: &Hub, accepted: bool) {
        let Some(index) = hub.mc.pending_on("env-1", WRITE) else {
            return;
        };
        let payload = hub.mc.calls.borrow()[index].2.clone();
        if payload["version"] != json!(self.version) {
            hub.mc.reply(&hub.engine, index, Err(stale()));
        } else if accepted {
            let version = self.version + 1;
            hub.mc
                .reply(&hub.engine, index, Ok(json!({"version": version})));
            self.say(hub, payload["settings"].clone());
        } else {
            hub.mc.reply(&hub.engine, index, Err(failure("Refused")));
        }
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(48))]

    /// However models are hidden, moved, starred and filtered, the list is
    /// favourites, others, then hidden ones; a custom model is never hidden;
    /// a move changes the place of its own model alone, among the rows
    /// listed beside it; and none of it asks the environment to save.
    #[test]
    fn models_stay_grouped_and_a_move_moves_one(
        steps in proptest::collection::vec(arrange(), 1..28)
    ) {
        let mut codex = provider(CODEX, CODEX);
        codex["models"] = REPORTED
            .iter()
            .map(|slug| json!({"slug": slug, "name": slug, "isCustom": *slug == "mine"}))
            .collect();
        let (hub, _dir) = opened(json!({}), vec![codex], true);
        let mut favorites: Vec<&str> = Vec::new();
        let mut hidden: Vec<&str> = Vec::new();
        let mut filter = "";
        let everything = |filter: &str| {
            act(&hub, "filterModels", json!({"query": ""}));
            let whole = slugs(&models(&hub));
            act(&hub, "filterModels", json!({"query": filter}));
            whole
        };
        for step in &steps {
            let (whole, listed) = (everything(filter), slugs(&models(&hub)));
            match step {
                Arrange::Hide(m, on) => {
                    act(&hub, "modelHidden", json!({"slug": REPORTED[*m], "hidden": on}));
                    hidden.retain(|s| *s != REPORTED[*m]);
                    if *on && REPORTED[*m] != "mine" {
                        hidden.push(REPORTED[*m]);
                    }
                }
                Arrange::HideAll(on) => {
                    act(&hub, "modelsHidden", json!({"hidden": on}));
                    hidden = REPORTED.iter().copied().filter(|s| *on && *s != "mine").collect();
                }
                Arrange::Move(m, by) => {
                    let slug = REPORTED[*m];
                    act(&hub, "modelMove", json!({"slug": slug, "by": by}));
                    let mut beside: Vec<String> = listed
                        .iter()
                        .filter(|s| group(s, &favorites, &hidden) == group(slug, &favorites, &hidden))
                        .cloned()
                        .collect();
                    let expected = if let Some(from) = beside.iter().position(|s| s == slug) {
                        let to = (from as i64 + by).clamp(0, beside.len() as i64 - 1);
                        let moved = beside.remove(from);
                        beside.insert(to as usize, moved);
                        beside
                    } else {
                        Vec::new()
                    };
                    let now: Vec<String> = slugs(&models(&hub))
                        .into_iter()
                        .filter(|s| expected.contains(s))
                        .collect();
                    prop_assert_eq!(now, expected, "{:?}", step);
                    let others = |list: Vec<String>| -> Vec<String> {
                        list.into_iter().filter(|s| s != slug).collect()
                    };
                    prop_assert_eq!(others(everything(filter)), others(whole), "{:?}", step);
                }
                Arrange::Filter(f) => {
                    filter = FILTERS[*f];
                    act(&hub, "filterModels", json!({"query": filter}));
                }
                Arrange::Favorite(m) => {
                    if favorites.contains(&REPORTED[*m]) {
                        favorites.retain(|s| *s != REPORTED[*m]);
                    } else {
                        favorites.push(REPORTED[*m]);
                    }
                    let starred = favorites
                        .iter()
                        .map(|s| json!({"provider": CODEX, "model": s}))
                        .collect();
                    Settings::of(&hub.engine).write_device(&hub.engine, "favorites", starred);
                    // The page follows this device's settings when it next draws.
                    act(&hub, "filterModels", json!({"query": filter}));
                }
            }
            let rows = models(&hub);
            let mut expected: Vec<&str> =
                REPORTED.iter().copied().filter(|s| s.contains(filter)).collect();
            expected.sort_unstable();
            let mut found = slugs(&rows);
            found.sort_unstable();
            prop_assert_eq!(found, expected, "{:?}", step);
            let groups: Vec<u8> = rows
                .iter()
                .map(|r| group(&slug_of(r), &favorites, &hidden))
                .collect();
            prop_assert!(groups.is_sorted(), "{:?} left {:?}", step, slugs(&rows));
            for (index, row) in rows.iter().enumerate() {
                prop_assert_eq!(&row["hidden"], &json!(groups[index] == 2), "{}", row);
                let first = index == 0 || groups[index - 1] != groups[index];
                let last = groups.get(index + 1) != Some(&groups[index]);
                prop_assert_eq!(&row["first"], &json!(first), "{}", row);
                prop_assert_eq!(&row["last"], &json!(last), "{}", row);
            }
        }
        settle(&hub);
        prop_assert_eq!(count(&hub, WRITE), 0);
    }

    /// Custom models added, edited and removed while the MC answers saves in
    /// its own time: what the user typed goes only once the environment holds
    /// it, or when the user changes it; an open editor closes only when its
    /// model is saved as edited, removed or left; and a model another client
    /// saved is neither listed twice nor stripped of its name by an add.
    #[test]
    fn what_was_typed_for_a_model_stays_until_it_is_saved(
        steps in proptest::collection::vec(edit(), 1..36)
    ) {
        let (hub, _dir) = opened(json!({}), vec![provider(CODEX, CODEX)], true);
        let mut held = Held { document: json!({}), version: 1 };
        // The draft the user last pressed Save for, until they change it.
        let mut pressed = Json::Null;
        for step in &steps {
            let before = card(&hub, CODEX);
            let typed = before["newModel"].as_str().unwrap().to_owned();
            let draft = before["modelDraft"].clone();
            let customs = held.customs();
            match step {
                Edit::Type(t) => act(&hub, "modelSlug", json!({"slug": TYPED[*t]})),
                Edit::Add => act(&hub, "addModel", json!({"slug": typed})),
                Edit::Open(m) => act(&hub, "editModel", json!({"slug": TYPED[*m]})),
                Edit::Name(n) => act(&hub, "modelDraft", json!({"name": format!("Name {n}")})),
                Edit::Save => act(&hub, "saveModel", json!({"slug": draft["slug"]})),
                Edit::Remove(m) => act(&hub, "removeModel", json!({"slug": TYPED[*m]})),
                Edit::Read => settle(&hub),
                Edit::Write(accepted) => held.answer(&hub, *accepted),
                Edit::TheyAdd(m) => {
                    if held.custom(TYPED[*m]).is_none() {
                        let mut all = customs.clone();
                        all.push(json!({"slug": TYPED[*m], "name": "Theirs"}));
                        let mut document = held.document.clone();
                        document["providerInstances"][CODEX] =
                            json!({"driver": CODEX, "config": {"customModels": all}});
                        held.say(&hub, document);
                    }
                }
            }
            let after = card(&hub, CODEX);
            match step {
                Edit::Type(t) => prop_assert_eq!(&after["newModel"], TYPED[*t]),
                _ if after["newModel"] != json!(typed) => {
                    prop_assert_eq!(&after["newModel"], "", "{:?}", step);
                    prop_assert!(held.custom(&typed).is_some(), "{:?} lost {}", step, typed);
                }
                _ => {}
            }
            if draft["slug"].is_string() && !matches!(step, Edit::Open(_) | Edit::Name(_)) {
                let slug = draft["slug"].as_str().unwrap();
                let removed = matches!(step, Edit::Remove(m) if TYPED[*m] == slug);
                // A save reads the document before it writes, so it finishes
                // when that read is answered: by a settle, by the write
                // coming back, or by the settings another client's change
                // brings. A save of what the environment already holds
                // writes nothing and is done the moment it reads. Only a
                // draft the user pressed Save for closes that way.
                let answered = matches!(step, Edit::Write(true) | Edit::Read)
                    || (matches!(step, Edit::TheyAdd(_)) && pressed == draft);
                let saved =
                    answered && after["customModels"].as_array().unwrap().contains(&draft);
                prop_assert!(
                    after["modelDraft"] == draft || removed || saved,
                    "{:?} closed {}", step, draft
                );
            }
            match step {
                Edit::Save => pressed = draft.clone(),
                Edit::Open(_) | Edit::Name(_) => pressed = Json::Null,
                _ => {}
            }
            let mut names: Vec<String> = held
                .customs()
                .iter()
                .map(|m| m.as_str().or(m["slug"].as_str()).unwrap().to_owned())
                .collect();
            let all = names.len();
            names.sort();
            names.dedup();
            prop_assert_eq!(names.len(), all, "{:?}", held.customs());
        }
        // Nothing is left asking once the MC has answered everything.
        for _ in 0..64 {
            settle(&hub);
            if hub.mc.pending_on("env-1", WRITE).is_none() {
                break;
            }
            held.answer(&hub, true);
        }
        prop_assert!(hub.mc.pending_on("env-1", WRITE).is_none());
        prop_assert!(hub.mc.pending_on("env-1", READ).is_none());
    }
}

/// A model another client saved with a name while this add was on its way
/// keeps that name.
#[test]
fn adding_a_model_another_client_saved_first_keeps_theirs() {
    let (hub, _dir) = opened(json!({}), vec![provider(CODEX, CODEX)], true);
    let mut held = Held {
        document: json!({}),
        version: 1,
    };
    act(&hub, "addModel", json!({"slug": "one"}));
    settle(&hub);
    let theirs = json!({"slug": "one", "name": "Theirs"});
    held.say(
        &hub,
        json!({"providerInstances": {CODEX: {"driver": CODEX, "config": {"customModels": [theirs]}}}}),
    );
    for _ in 0..4 {
        held.answer(&hub, true);
        settle(&hub);
    }
    assert_eq!(held.customs(), [theirs]);
}

/// Saving a model the environment already holds as edited writes nothing, so
/// the save is done as soon as it has read the document: here the settings
/// another client's change brings answer that read, and the editor closes.
#[test]
fn saving_a_model_already_held_as_edited_closes_its_editor() {
    let (hub, _dir) = opened(json!({}), vec![provider(CODEX, CODEX)], true);
    let mut held = Held {
        document: json!({}),
        version: 1,
    };
    let theirs = |slug: &str| json!({"slug": slug, "name": "Theirs"});
    let say = |held: &mut Held, all: Vec<Json>| {
        let mut document = held.document.clone();
        document["providerInstances"][CODEX] =
            json!({"driver": CODEX, "config": {"customModels": all}});
        held.say(&hub, document);
    };

    say(&mut held, vec![theirs("one")]);
    act(&hub, "editModel", json!({"slug": "one"}));
    let draft = card(&hub, CODEX)["modelDraft"].clone();
    assert_eq!(draft["slug"], json!("one"));

    act(&hub, "saveModel", json!({"slug": "one"}));
    // The save is still reading the document, so the editor stays open.
    assert_eq!(card(&hub, CODEX)["modelDraft"], draft);

    say(&mut held, vec![theirs("one"), theirs("two")]);
    assert_eq!(card(&hub, CODEX)["modelDraft"], Json::Null);
    let shown = card(&hub, CODEX);
    assert!(shown["customModels"].as_array().unwrap().contains(&draft));
    // Nothing was written: the environment already held it that way.
    settle(&hub);
    assert!(hub.mc.pending_on("env-1", WRITE).is_none());
}
