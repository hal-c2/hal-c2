//! Reviewing changes on a phone (features/mobile/review-and-diffs.feature),
//! mobile-qt's MobileReviewSteps: the shared DiffPanel on the thread's own
//! screen, its sources (turns, the working tree, branch changes), and
//! comments begun by tapping or holding a line. The fake MC side is put on
//! the scenario's MC by the Background step alone: checkpoint diffs per
//! turn, and `review.getDiffPreview` whole or cut short (its files listed,
//! each one's patch asked for when opened, failing as often as a step says).

use std::collections::{BTreeMap, HashMap};

use hal_c2_shell::thread_view::diff::{Diff, DiffModel};
use hal_c2_shell::thread_view::rows::RowSource;
use hal_c2_shell::thread_view::thread_diff::{DiffTab, ThreadDiff};
use ljos::item::PointerEvent;
use ljos::prelude::{ObjectId, Value as Js};
use serde_json::{Value, json};

use crate::harness::{Failure, Outcome, Q, Steps, show};
use crate::phone::PhoneWorld;
use crate::phone::thread::{have_thread, open_thread};
use crate::steps::stream::{FakeStreams, add_item, set, settle_run, start_run};
use crate::steps::{panel, review_diff, terminal, timeline_details};
use crate::world::World;
use crate::{expect, fail};

const TITLE: &str = "Fix checkout";
const CART: &str = "src/cart.ts";
const PRICE: &str = "src/price.ts";

/// One file's patch: a context line, `removed` lines taken away, then
/// `added` lines ("+export const <name><n> = <n>;" at new line n+1), so a
/// step can tap a line by its new number.
fn patch_of(path: &str, name: &str, added: usize, removed: usize) -> String {
    let mut patch = format!(
        "diff --git a/{path} b/{path}\n--- a/{path}\n+++ b/{path}\n@@ -1,{} +1,{} @@\n const start = 0;\n",
        removed + 1,
        added + 1
    );
    for n in 1..=removed {
        patch.push_str(&format!("-export const old{n} = {n};\n"));
    }
    for n in 2..=added + 1 {
        patch.push_str(&format!("+export const {name}{n} = {n};\n"));
    }
    patch
}

fn rename_patch() -> String {
    "diff --git a/src/cart.ts b/src/basket.ts\nsimilarity index 90%\nrename from src/cart.ts\nrename to src/basket.ts\n\
     --- a/src/cart.ts\n+++ b/src/basket.ts\n@@ -1,2 +1,2 @@\n const start = 0;\n-export const total = 1;\n+export const total = 2;\n"
        .to_owned()
}

fn binary_patch(path: &str) -> String {
    format!(
        "diff --git a/{path} b/{path}\nnew file mode 100644\nindex 0000000..1234567\nBinary files /dev/null and b/{path} differ\n"
    )
}

fn hash_of(text: &str) -> u64 {
    use std::hash::{Hash, Hasher};
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    text.hash(&mut hasher);
    hasher.finish()
}

/// The MC's side of this file's scenarios, as its Background sets it up.
#[derive(Default)]
struct FakeMobileReview {
    /// This file's review is the scenario's (mobile/review-and-diffs): the
    /// steps it takes from the shared ones are its own only then.
    installed: bool,
    /// Turn number -> its patch.
    turns: BTreeMap<i64, String>,
    full: String,
    working_tree: String,
    branch: String,
    /// The review lists its files without their patches.
    lazy: bool,
    lazy_files: Vec<Value>,
    file_patches: HashMap<String, String>,
    /// Times a file's load still fails.
    file_failures: HashMap<String, usize>,
    file_partial: bool,
    fail_turn_diff: bool,
    last_note: String,
    /// A selection a step has yet to start a comment on.
    pending_last: i32,
    /// Every review.getDiffPreview payload.
    asked: Vec<Value>,
    /// The files of the diff the user reviewed earlier.
    seen_paths: Vec<String>,
    /// The patch lines the earlier read drew.
    seen_lines: Vec<String>,
}

fn fake(world: &mut World) -> &mut FakeMobileReview {
    world.mc.part::<FakeMobileReview>()
}

/// Whether the scenario reviews on this file's fake, so a step the shared
/// steps define too is the phone review's, not theirs.
pub(super) fn reviewing(world: &mut World) -> bool {
    fake(world).installed
}

/// This file's calls, answered from the fake above, replacing the other
/// domains' handlers on this scenario's MC alone.
fn install_fake(world: &mut World) {
    fake(world).installed = true;
    let mc = &mut world.mc;
    mc.on_rpc("orchestration.getTurnDiff", |mc, rpc| {
        let review = mc.part::<FakeMobileReview>();
        if review.fail_turn_diff {
            mc.refuse(rpc, "the checkpoint diffs are busy");
            return Ok(());
        }
        let to = rpc.payload["toTurnCount"].as_i64().unwrap_or(0);
        let patch = review.turns.get(&to).cloned().unwrap_or_default();
        mc.reply(rpc, json!({"diff": patch}));
        Ok(())
    });
    mc.on_rpc("orchestration.getFullThreadDiff", |mc, rpc| {
        let review = mc.part::<FakeMobileReview>();
        if review.fail_turn_diff {
            mc.refuse(rpc, "the checkpoint diffs are busy");
            return Ok(());
        }
        let full = review.full.clone();
        mc.reply(rpc, json!({"diff": full}));
        Ok(())
    });
    mc.on_rpc("review.getDiffPreview", |mc, rpc| {
        let review = mc.part::<FakeMobileReview>();
        review.asked.push(rpc.payload.clone());
        let wanted = &rpc.payload["file"];
        if wanted.is_object() {
            let path = wanted["path"].as_str().unwrap_or("").to_owned();
            if let Some(left) = review.file_failures.get_mut(&path)
                && *left > 0
            {
                *left -= 1;
                mc.refuse(rpc, "Could not load the diff. Select the file to retry.");
                return Ok(());
            }
            let patch = review.file_patches.get(&path).cloned().unwrap_or_default();
            let result = json!({
                "cwd": rpc.payload["cwd"], "generatedAt": "2026-09-23T10:00:00Z",
                "sources": [{
                    "id": wanted["sourceKind"], "kind": wanted["sourceKind"],
                    "title": "Working tree", "baseRef": null, "headRef": "feature/cart",
                    "diff": patch, "diffHash": format!("file-{}", hash_of(&patch)),
                    "truncated": review.file_partial,
                }],
            });
            mc.reply(rpc, result);
            return Ok(());
        }
        let lazy = review.lazy;
        let source = |kind: &str, title: &str, base_ref: Value, patch: &str| {
            let cut = lazy && kind == "working-tree";
            let mut entry = json!({
                "id": kind, "kind": kind, "title": title, "baseRef": base_ref,
                "headRef": "feature/cart",
                "diff": if cut { "" } else { patch },
                "diffHash": format!("{kind}-{}-{lazy}", hash_of(patch)),
                "truncated": cut,
            });
            if cut {
                entry["files"] = Value::Array(review.lazy_files.clone());
            }
            entry
        };
        let result = json!({
            "cwd": rpc.payload["cwd"], "generatedAt": "2026-09-23T10:00:00Z",
            "sources": [
                source("working-tree", "Working tree", Value::Null, &review.working_tree),
                source("branch-range", "Branch", json!("main"), &review.branch),
            ],
        });
        mc.reply(rpc, result);
        Ok(())
    });
}

/// A finished turn that changed `paths` with `patch`, and the checkpoint
/// it left, as mobile-qt's finishTurn writes one.
fn finish_turn(world: &mut World, turn: i64, paths: &[&str], patch: String) -> Outcome {
    let run = start_run(world, 0, "running")?;
    let files: Vec<Value> = paths
        .iter()
        .map(|path| json!({"path": path, "kind": "modified", "additions": 2, "deletions": 0}))
        .collect();
    add_item(
        world,
        "assistant_message",
        json!({"text": format!("Answer {turn}")}),
    )?;
    add_item(
        world,
        "checkpoint",
        json!({"checkpointId": format!("cp-{turn}"), "scopeId": "scope-1", "files": files}),
    )?;
    settle_run(world, "completed", 30)?;
    set(
        world,
        "checkpoint",
        &format!("cp-{turn}"),
        json!({"id": format!("cp-{turn}"), "scopeId": "scope-1", "runId": run,
               "appRunOrdinal": turn, "status": "ready", "files": files}),
    )?;
    fake(world).turns.insert(turn, patch);
    world.sync()
}

// --- The panel -----------------------------------------------------------

/// The thread's DiffPanel's source, the shell's Diff tab.
fn tab_object(world: &World) -> Option<ObjectId> {
    let panel = world.find("diffPanel")?;
    match world.read(panel, "source") {
        Js::Object(tab) => Some(tab),
        _ => None,
    }
}

fn tab<R>(world: &World, f: impl FnOnce(&DiffTab) -> R) -> Option<R> {
    ThreadDiff::read(world.engine(), tab_object(world)?, f)
}

fn diff<R>(world: &World, f: impl FnOnce(&Diff) -> R) -> Option<R> {
    let engine = world.engine();
    let model = ThreadDiff::model(engine, tab_object(world)?)?;
    DiffModel::read(engine, model, f)
}

fn act(world: &mut World, f: impl FnOnce(&mut DiffTab)) -> Outcome {
    let Some(tab) = tab_object(world) else {
        fail!("the thread shows no diff");
    };
    ThreadDiff::update(world.engine(), tab, f);
    world.sync()
}

fn status(world: &World) -> String {
    tab(world, |t| t.status().to_owned()).unwrap_or_default()
}

fn selection(world: &World) -> i32 {
    tab(world, |t| t.selection()).unwrap_or(i32::MIN)
}

fn paths(world: &World) -> Vec<String> {
    diff(world, |d| d.paths()).unwrap_or_default()
}

fn describe(world: &World) -> String {
    let (status, message) =
        tab(world, |t| (t.status().to_owned(), t.message().to_owned())).unwrap_or_default();
    format!(
        "the diff ({status}: {message}) shows {}; the screen says: {}",
        paths(world).join(", "),
        world.texts().join(" | ")
    )
}

fn shows(world: &World, text: &str) -> bool {
    world.texts().iter().any(|t| t.contains(text))
}

fn wait_loaded(world: &mut World) -> Outcome {
    world.wait_until(
        |w| tab_object(w).is_some() && !matches!(status(w).as_str(), "loading" | "idle" | ""),
        |w| format!("the diff to load; {}", describe(w)),
    )
}

/// The thread's Diff screen on whatever it opens on, done loading.
fn review_screen(world: &mut World) -> Outcome {
    if world.find("diffPanel").is_none() {
        world.touch("openDiff")?;
    }
    world.wait_until(
        |w| w.find("diffPanel").is_some(),
        |w| {
            format!(
                "the diff screen; the screen says: {}",
                w.texts().join(" | ")
            )
        },
    )?;
    wait_loaded(world)
}

/// Picks `label` ("Working tree", "Turn 2") from what the picker offers.
fn pick(world: &mut World, label: &str) -> Outcome {
    let find = |w: &World| {
        tab(w, |t| t.choices())
            .unwrap_or_default()
            .into_iter()
            .find(|(_, l)| l == label)
            .map(|(value, _)| value)
    };
    world.wait_until(
        |w| find(w).is_some(),
        |w| {
            format!(
                "the picker to offer {label}; it offers {:?}",
                tab(w, |t| t.choices()).unwrap_or_default()
            )
        },
    )?;
    // The user opens the picker and touches the choice, as its
    // onActivated is what selects it.
    world.touch("diffTurnPicker")?;
    let picker = world.item("diffTurnPicker")?;
    let Js::Object(popup) = world.read(picker, "popup") else {
        fail!("the picker has no popup");
    };
    let row = move |w: &World| match w.read(popup, "contentItem") {
        Js::Object(list) => w.find_under(list, |engine, item| {
            engine
                .to_js_string(&engine.read_by_name(item, "text"))
                .to_string()
                == label
        }),
        _ => None,
    };
    world.wait_until(
        |w| w.flag(popup, "opened") && row(w).is_some(),
        |w| {
            format!(
                "the picker to show {label}; the screen says: {}",
                w.texts().join(" | ")
            )
        },
    )?;
    let Some(item) = row(world) else {
        fail!("{label} went away");
    };
    let Some(value) = find(world) else {
        fail!("{label} went away");
    };
    world.touch_item(item)?;
    world.wait_until(
        move |w| tab(w, |t| t.selection()) == Some(value),
        |w| format!("{label} to be selected; {}", describe(w)),
    )?;
    wait_loaded(world)
}

/// An entry of the panel's options menu.
fn choose_option(world: &mut World, entry: &str) -> Outcome {
    world.touch("diffOptions")?;
    world.wait_until(
        |w| w.find(entry).is_some_and(|item| w.flag(item, "visible")),
        |_| "the diff's options to open".into(),
    )?;
    world.advance(300)?;
    world.sync()?;
    world.touch(entry)?;
    world.sync()
}

fn file_of(world: &World, path: &str) -> Outcome<usize> {
    match diff(world, |d| d.file_of(path)).flatten() {
        Some(file) => Ok(file),
        None => fail!("{path} is not in the diff; {}", describe(world)),
    }
}

fn expanded(world: &World, path: &str) -> bool {
    diff(world, |d| d.file_of(path).is_some_and(|f| d.expanded(f))).unwrap_or(false)
}

fn state_of(world: &World, path: &str) -> String {
    diff(world, |d| {
        d.file_of(path)
            .map(|f| d.state(f).to_owned())
            .unwrap_or_else(|| "missing".into())
    })
    .unwrap_or_default()
}

fn header_role(world: &World, path: &str, role: &str) -> Js {
    diff(world, |d| {
        d.file_of(path)
            .and_then(|f| d.row_of_file(f))
            .map(|row| d.data(row, role))
    })
    .flatten()
    .unwrap_or(Js::Undefined)
}

fn number(value: &Js) -> i64 {
    match value {
        Js::Undefined | Js::Null => -1,
        other => other.to_number() as i64,
    }
}

fn text(value: &Js) -> String {
    match value {
        Js::String(s) => s.to_string(),
        _ => String::new(),
    }
}

/// The text of every patch line the diff has rows for.
fn patch_lines(world: &World) -> Vec<String> {
    diff(world, |d| {
        (0..d.row_count())
            .filter(|row| text(&d.data(*row, "kind")) == "line")
            .map(|row| text(&d.data(row, "text")))
            .collect()
    })
    .unwrap_or_default()
}

/// The model rows that are lines of `path`.
fn line_rows(world: &World, path: &str) -> usize {
    diff(world, |d| {
        let Some(file) = d.file_of(path) else {
            return 0;
        };
        (0..d.row_count())
            .filter(|row| {
                text(&d.data(*row, "kind")) == "line"
                    && number(&d.data(*row, "file")) == file as i64
            })
            .count()
    })
    .unwrap_or(0)
}

/// The model row of `path`'s line whose new number is `line`.
fn row_of_line(world: &World, path: &str, line: i32) -> Option<usize> {
    diff(world, |d| {
        let file = d.file_of(path)?;
        (0..d.row_count()).find(|row| {
            text(&d.data(*row, "kind")) == "line"
                && number(&d.data(*row, "file")) == file as i64
                && number(&d.data(*row, "newLine")) == i64::from(line)
        })
    })
    .flatten()
}

/// The shown line of `path` whose new number is `line`, scrolled to.
fn line_at(world: &mut World, path: &str, line: i32) -> Outcome<ObjectId> {
    let find = |w: &World| {
        let file = diff(w, |d| d.file_of(path)).flatten()? as i64;
        w.find_where(|engine, item| {
            if engine
                .to_js_string(&engine.read_by_name(item, "objectName"))
                .to_string()
                != "diffLine"
            {
                return false;
            }
            let Js::Object(row) = engine.read_by_name(item, "row") else {
                return false;
            };
            number(&engine.read_by_name(row, "newLine")) == i64::from(line)
                && number(&engine.read_by_name(row, "file")) == file
                && matches!(engine.read_by_name(item, "visible"), Js::Bool(true))
        })
    };
    world.wait_until(
        |w| row_of_line(w, path, line).is_some(),
        |w| format!("line {line} of {path} in the diff; {}", describe(w)),
    )?;
    if find(world).is_none()
        && let (Some(row), Some(rows)) = (row_of_line(world, path, line), world.find("diffRows"))
    {
        let engine = world.engine().clone();
        engine
            .invoke_by_name(
                rows,
                "positionViewAtIndex",
                &[Js::Int(row as i32), Js::Int(1)],
            )
            .map_err(|e| Failure(format!("positionViewAtIndex: {e:?}")))?;
        world.sync()?;
    }
    world.wait_until(
        |w| find(w).is_some(),
        |w| format!("line {line} of {path} to be shown; {}", describe(w)),
    )?;
    find(world).ok_or_else(|| Failure(format!("line {line} of {path} went away")))
}

/// A finger held on `item` past a long press, then lifted.
fn hold(world: &mut World, item: ObjectId) -> Outcome {
    let engine = world.engine().clone();
    let (width, height) = (
        engine.read_by_name(item, "width").to_number(),
        engine.read_by_name(item, "height").to_number(),
    );
    let (x, y) = match engine.invoke_by_name(
        item,
        "mapToItem",
        &[Js::Null, Js::from(width / 2.0), Js::from(height / 2.0)],
    ) {
        Ok(Js::Point(point)) => (point.x, point.y),
        other => fail!("no point for the line: {other:?}"),
    };
    world.pointer(|now| PointerEvent::press(x, y, now))?;
    world.advance(600)?;
    world.sync()?;
    world.pointer(|now| PointerEvent::release(x, y, now))?;
    world.sync()
}

fn hold_line(world: &mut World, path: &str, line: i32) -> Outcome {
    let item = line_at(world, path, line)?;
    hold(world, item)?;
    world.wait_until(
        |w| range_line(w) == line,
        |w| {
            format!(
                "line {line} to be marked; the range starts at {}",
                range_line(w)
            )
        },
    )
}

fn tap_line(world: &mut World, path: &str, line: i32) -> Outcome {
    let item = line_at(world, path, line)?;
    world.touch_item(item)?;
    world.sync()
}

fn range_line(world: &World) -> i32 {
    world
        .find("diffPanel")
        .map(|panel| number(&world.read(panel, "rangeLine")) as i32)
        .unwrap_or(-1)
}

fn range_mark_shown(world: &World) -> bool {
    world
        .find_where(|engine, item| {
            engine
                .to_js_string(&engine.read_by_name(item, "objectName"))
                .to_string()
                == "diffRangeMark"
                && matches!(engine.read_by_name(item, "visible"), Js::Bool(true))
        })
        .is_some()
}

fn popup(world: &World) -> Option<ObjectId> {
    world.find("diffCommentPopup")
}

fn popup_open(world: &World) -> bool {
    popup(world).is_some_and(|p| world.flag(p, "opened") || world.flag(p, "visible"))
}

fn await_popup(world: &mut World, open: bool) -> Outcome {
    world.wait_until(
        |w| popup_open(w) == open,
        |w| {
            format!(
                "the comment box to {}; the screen says: {}",
                if open { "open" } else { "close" },
                w.texts().join(" | ")
            )
        },
    )
}

fn heading(world: &World) -> String {
    world
        .find("diffCommentHeading")
        .map(|h| world.text_of(h, "text"))
        .unwrap_or_default()
}

fn comments(world: &World) -> Vec<Value> {
    world.state("composer")["reviewComments"]
        .as_array()
        .cloned()
        .unwrap_or_default()
}

/// The comment box's note, typed into as the user does.
fn write_note(world: &mut World, note: &str) -> Outcome {
    world.touch("diffCommentNote")?;
    world.type_text(note)?;
    world.sync()
}

fn lazy_with(world: &mut World, files: Vec<Value>, patches: &[(&str, String)]) {
    let review = fake(world);
    review.lazy = true;
    review.lazy_files = files;
    review.file_patches = patches
        .iter()
        .map(|(path, patch)| ((*path).to_owned(), patch.clone()))
        .collect();
}

fn touch_header(world: &mut World, path: &str) -> Outcome {
    world.touch(&format!("diffFile-{path}"))?;
    world.sync()
}

fn viewed_paths(world: &World) -> Vec<String> {
    tab(world, |t| t.viewed_paths()).unwrap_or_default()
}

/// The Viewed button in `path`'s file header, tapped as the user does.
fn touch_viewed(world: &mut World, path: &str) -> Outcome {
    let header_name = format!("diffFile-{path}");
    if world.find(&header_name).is_none()
        && let (Some(file), Some(rows)) = (
            diff(world, |d| d.file_of(path)).flatten(),
            world.find("diffRows"),
        )
        && let Some(row) = diff(world, |d| d.row_of_file(file)).flatten()
    {
        let engine = world.engine().clone();
        engine
            .invoke_by_name(
                rows,
                "positionViewAtIndex",
                &[Js::Int(row as i32), Js::Int(1)],
            )
            .map_err(|e| Failure(format!("positionViewAtIndex: {e:?}")))?;
        world.sync()?;
    }
    let header = world.item(&header_name)?;
    let button = world
        .find_under(header, |engine, item| {
            engine
                .to_js_string(&engine.read_by_name(item, "objectName"))
                .to_string()
                == "diffViewed"
                && matches!(engine.read_by_name(item, "visible"), Js::Bool(true))
        })
        .ok_or_else(|| {
            Failure(format!(
                "{path} has no visible Viewed control; {}",
                describe(world)
            ))
        })?;
    world.touch_item(button)?;
    world.sync()
}

pub fn register(steps: &mut Steps) {
    // The Background: three finished turns (the latest changed both files,
    // the second only the cart, the first only the price), a working tree
    // with both, and branch changes with only the price, so each source
    // reads differently.
    steps.step(
        &format!("the thread {Q} has changed {Q} and {Q}"),
        |world, c, _| {
            expect!(
                c[0] == TITLE && c[1] == CART && c[2] == PRICE,
                "this file's thread is {TITLE} changing {CART} and {PRICE}"
            );
            install_fake(world);
            {
                let review = fake(world);
                review.working_tree =
                    patch_of(CART, "rate", 15, 1) + &patch_of(PRICE, "cost", 6, 1);
                review.branch = patch_of(PRICE, "cost", 4, 1);
                review.full = patch_of(CART, "rate", 15, 1) + &patch_of(PRICE, "cost", 3, 1);
            }
            let id = have_thread(world, TITLE);
            world.phone().thread = id.clone();
            let environment = world.mc.environment_id.clone();
            let streams = world.mc.part::<FakeStreams>();
            streams.thread = id;
            streams.environment = environment;
            open_thread(world, TITLE)?;
            finish_turn(world, 1, &[PRICE], patch_of(PRICE, "cost", 3, 1))?;
            finish_turn(world, 2, &[CART], patch_of(CART, "rate", 5, 1))?;
            finish_turn(
                world,
                3,
                &[CART, PRICE],
                patch_of(CART, "rate", 15, 1) + &patch_of(PRICE, "cost", 3, 1),
            )
        },
    );

    // Opening a review, of a named source or as it opens.
    steps.step(&format!("the user reviews {Q}"), |world, _, _| {
        review_screen(world)
    });
    steps.step(&format!("the user is reviewing {Q}"), |world, c, _| {
        review_screen(world)?;
        if c[0].contains('/') {
            // A file, not the thread: the latest turn's, shown open.
            file_of(world, &c[0])?;
            if !expanded(world, &c[0]) {
                touch_header(world, &c[0])?;
            }
            let path = c[0].clone();
            world.wait_until(|w| line_rows(w, &path) > 0, describe)?;
        }
        Ok(())
    });
    steps.surface_step("the user is reviewing the working tree", |world, _, _| {
        review_screen(world)?;
        pick(world, "Working tree")
    });
    steps.surface_step("the user reviews the changes", |world, c, t| {
        if !reviewing(world) {
            return review_diff::reviews_the_changes(world, c, t);
        }
        review_screen(world)?;
        pick(world, "Working tree")
    });
    steps.step("the user reviews the latest turn", |world, _, _| {
        review_screen(world)?;
        if selection(world) != -1 {
            pick(world, "Latest turn")
        } else if status(world) == "ready" {
            // Already on it: reviewing it again reads it again.
            choose_option(world, "diffReload")?;
            wait_loaded(world)
        } else {
            Ok(())
        }
    });
    steps.step(
        &format!("the user reviews the (.+) of {Q}"),
        |world, c, _| {
            review_screen(world)?;
            let label = match c[0].as_str() {
                "working tree" => "Working tree",
                "branch changes" => "Branch changes",
                "latest turn" => "Latest turn",
                "second turn" => "Turn 2",
                other => fail!("no diff source is called {other}"),
            };
            pick(world, label)
        },
    );
    steps.surface_step(
        "the diff shows the (working tree|branch changes|latest turn|second turn)",
        |world, c, t| {
            if !reviewing(world) && c[0] == "latest turn" {
                return review_diff::shows_latest_turn(world, c, t);
            }
            let (want, files): (i32, Vec<&str>) = match c[0].as_str() {
                "working tree" => (-2, vec![CART, PRICE]),
                "branch changes" => (-3, vec![PRICE]),
                "latest turn" => (-1, vec![CART, PRICE]),
                _ => (2, vec![CART]),
            };
            let files: Vec<String> = files.into_iter().map(str::to_owned).collect();
            let wanted = files.clone();
            world.wait_until(
                move |w| selection(w) == want && paths(w) == wanted,
                describe,
            )?;
            for path in files {
                world.item(&format!("diffFile-{path}"))?;
            }
            Ok(())
        },
    );
    steps.step("the user switches to the working tree", |world, _, _| {
        review_screen(world)?;
        pick(world, "Working tree")
    });
    steps.step(
        "the user switches to the working tree and back",
        |world, _, _| {
            pick(world, "Working tree")?;
            expect!(
                !viewed_paths(world).contains(&CART.to_owned()),
                "the cart is viewed in the working tree too; {:?}",
                viewed_paths(world)
            );
            pick(world, "Latest turn")
        },
    );

    // The changed files as a list beside the diff.
    steps.step("the user hides the changed files list", |world, _, _| {
        if world
            .find("diffTreeRows")
            .is_none_or(|t| !world.flag(t, "visible"))
        {
            choose_option(world, "diffTree")?;
        }
        world.wait_until(
            |w| w.find("diffTreeRows").is_some_and(|t| w.flag(t, "visible")),
            describe,
        )?;
        choose_option(world, "diffTree")
    });
    steps.step("only the diff is shown", |world, _, _| {
        expect!(
            world
                .find("diffTreeRows")
                .is_none_or(|t| !world.flag(t, "visible")),
            "the changed files list is still shown; {}",
            describe(world)
        );
        world.item("diffRows").map(|_| ())
    });
    steps.step("the user shows the changed files list", |world, _, _| {
        choose_option(world, "diffTree")
    });
    steps.surface_step(
        "\"(src/[^\"]*)\" and \"(src/[^\"]*)\" are listed",
        |world, c, _| {
            world.wait_until(
                |w| w.find("diffTreeRows").is_some_and(|t| w.flag(t, "visible")),
                describe,
            )?;
            let listed: Vec<String> = diff(world, |d| d.tree())
                .unwrap_or_default()
                .into_iter()
                .filter(|node| node["kind"] == "file")
                .filter_map(|node| node["path"].as_str().map(str::to_owned))
                .collect();
            expect!(
                listed.contains(&c[0]) && listed.contains(&c[1]),
                "the list holds {}",
                listed.join(", ")
            );
            expect!(
                shows(world, "cart.ts") && shows(world, "price.ts"),
                "the screen says: {}",
                world.texts().join(" | ")
            );
            Ok(())
        },
    );

    // One file open and closed.
    steps.step(&format!("the user collapses {Q}"), |world, c, _| {
        file_of(world, &c[0])?;
        if expanded(world, &c[0]) {
            touch_header(world, &c[0])?;
        }
        Ok(())
    });
    steps.step(&format!("the changes in {Q} are hidden"), |world, c, _| {
        expect!(
            !expanded(world, &c[0]) && line_rows(world, &c[0]) == 0,
            "{}",
            describe(world)
        );
        Ok(())
    });
    steps.surface_step(&format!("the user expands {Q}"), |world, c, t| {
        if !reviewing(world) {
            return panel::expands(world, c, t);
        }
        file_of(world, &c[0])?;
        if !expanded(world, &c[0]) {
            touch_header(world, &c[0])?;
        }
        Ok(())
    });
    steps.step(&format!("the changes in {Q} are shown"), |world, c, _| {
        let path = c[0].clone();
        world.wait_until(
            move |w| expanded(w, &path) && line_rows(w, &path) > 0,
            describe,
        )
    });

    // Viewed marks on files, remembered per diff source.
    steps.step(&format!("the user marks {Q} as viewed"), |world, c, _| {
        touch_viewed(world, &c[0])
    });
    steps.step(
        &format!("the user marks {Q} as not viewed"),
        |world, c, _| touch_viewed(world, &c[0]),
    );
    steps.step(
        &format!("{Q} is collapsed and shown as viewed"),
        |world, c, _| {
            let path = c[0].clone();
            world.wait_until(
                move |w| {
                    viewed_paths(w).contains(&path)
                        && !expanded(w, &path)
                        && line_rows(w, &path) == 0
                },
                describe,
            )
        },
    );
    steps.step(&format!("{Q} is expanded again"), |world, c, _| {
        let path = c[0].clone();
        world.wait_until(
            move |w| {
                !viewed_paths(w).contains(&path) && expanded(w, &path) && line_rows(w, &path) > 0
            },
            describe,
        )
    });
    steps.step(
        &format!("the user marked {Q} as viewed in the latest turn"),
        |world, c, _| {
            review_screen(world)?;
            let path = c[0].clone();
            touch_viewed(world, &path)?;
            world.wait_until(
                move |w| viewed_paths(w).contains(&path) && !expanded(w, &path),
                describe,
            )
        },
    );
    steps.step(
        &format!("{Q} is still viewed in the latest turn"),
        |world, c, _| {
            let path = c[0].clone();
            world.wait_until(
                move |w| viewed_paths(w).contains(&path) && !expanded(w, &path),
                describe,
            )
        },
    );

    // Nothing to show.
    steps.step("the latest turn changed nothing", |world, _, _| {
        finish_turn(world, 4, &[], String::new())
    });
    steps.step("the user is told the diff is empty", |world, _, _| {
        world.wait_until(|w| status(w) == "empty", describe)?;
        expect!(
            shows(world, "No changes in the latest turn"),
            "the screen says: {}",
            world.texts().join(" | ")
        );
        Ok(())
    });
    steps.step(
        &format!("{Q} has no ready turn diffs and its worktree has no changes"),
        |world, _, _| {
            for turn in 1..=3 {
                set(
                    world,
                    "checkpoint",
                    &format!("cp-{turn}"),
                    json!({"status": "stale"}),
                )?;
            }
            fake(world).working_tree.clear();
            world.sync()
        },
    );
    steps.step(
        "the user is told there are no review diffs",
        |world, _, _| {
            world.wait_until(|w| status(w) == "empty", describe)?;
            expect!(
                shows(world, "No changes"),
                "the screen says: {}",
                world.texts().join(" | ")
            );
            Ok(())
        },
    );
    steps.step(
        "the user is told the thread has no ready turn diffs and the worktree diff is empty",
        |world, _, _| {
            let message = tab(world, |t| t.message().to_owned()).unwrap_or_default();
            expect!(message == "No uncommitted changes.", "{}", describe(world));
            for (_, label) in tab(world, |t| t.choices()).unwrap_or_default() {
                expect!(
                    !label.starts_with("Turn") && label != "Latest turn",
                    "a turn is offered: {label}"
                );
            }
            Ok(())
        },
    );

    // The choice of turns, newest first.
    steps.step(
        &format!("{Q} has three turns with ready diffs"),
        |world, _, _| {
            review_screen(world)?;
            world.wait_until(
                |w| tab(w, |t| t.latest_turn()) == Some(3),
                |w| format!("the latest turn is {:?}", tab(w, |t| t.latest_turn())),
            )
        },
    );
    steps.step(
        "the user opens the choice of diffs to review",
        |world, _, _| {
            review_screen(world)?;
            world.touch("diffTurnPicker")?;
            let picker = world.item("diffTurnPicker")?;
            world.wait_until(
                move |w| match w.read(picker, "popup") {
                    Js::Object(popup) => w.flag(popup, "opened") || w.flag(popup, "visible"),
                    _ => false,
                },
                |_| "the choice of diffs to open".into(),
            )
        },
    );
    steps.step(
        "the turns are listed from the third to the first",
        |world, _, _| {
            let labels: Vec<String> = tab(world, |t| t.choices())
                .unwrap_or_default()
                .into_iter()
                .map(|(_, l)| l)
                .collect();
            let turns: Vec<&String> = labels.iter().filter(|l| l.starts_with("Turn ")).collect();
            expect!(
                turns == ["Turn 3", "Turn 2", "Turn 1"],
                "the picker offers {}",
                labels.join(", ")
            );
            expect!(
                shows(world, "Turn 3"),
                "the screen says: {}",
                world.texts().join(" | ")
            );
            Ok(())
        },
    );
    steps.step(&format!("{Q} is the third"), |world, c, _| {
        let latest = tab(world, |t| t.latest_turn()).unwrap_or(0);
        expect!(latest == 3, "the latest turn is {latest}");
        let first = tab(world, |t| t.choices().first().cloned()).flatten();
        expect!(
            first.as_ref().is_some_and(|(_, l)| *l == c[0]),
            "the picker starts with {first:?}"
        );
        Ok(())
    });

    // Comments on lines.
    steps.step(
        &format!("the user selects lines (\\d+) to (\\d+) and writes {Q}"),
        |world, c, _| {
            let (first, last): (i32, i32) = (c[0].parse().unwrap_or(0), c[1].parse().unwrap_or(0));
            fake(world).last_note = c[2].clone();
            hold_line(world, CART, first)?;
            tap_line(world, CART, last)?;
            await_popup(world, true)?;
            write_note(world, &c[2])?;
            world.touch("diffCommentAdd")?;
            await_popup(world, false)
        },
    );
    steps.step(
        &format!("the comment is attached to lines (\\d+) to (\\d+) in the draft for {Q}"),
        |world, c, _| {
            world.wait_until(
                |w| comments(w).len() == 1,
                |w| {
                    format!(
                        "the comment; the composer is {}",
                        show(&w.state("composer"))
                    )
                },
            )?;
            let chip = comments(world).remove(0);
            let note = fake(world).last_note.clone();
            expect!(
                chip["label"] == format!("src/cart.ts L{}-{}", c[0], c[1]) && chip["text"] == note,
                "the draft carries {}",
                show(&chip)
            );
            Ok(())
        },
    );
    steps.step("the user taps line (\\d+)", |world, c, _| {
        tap_line(world, CART, c[0].parse().unwrap_or(0))
    });
    steps.step("a comment on line (\\d+) is started", |world, c, _| {
        await_popup(world, true)?;
        let Some(popup) = popup(world) else {
            fail!("no comment box");
        };
        let first = number(&world.read(popup, "first"));
        expect!(
            first.to_string() == c[0],
            "the comment starts at line {first}"
        );
        let heading = heading(world);
        expect!(
            heading == format!("Line {}", c[0]),
            "the heading reads {heading}"
        );
        Ok(())
    });
    steps.step("the user touches and holds line (\\d+)", |world, c, _| {
        hold_line(world, CART, c[0].parse().unwrap_or(0))
    });
    steps.step(
        "line (\\d+) is marked as the start of a range",
        |world, c, _| {
            let line = range_line(world);
            expect!(
                line.to_string() == c[0] && range_mark_shown(world),
                "the range starts at {line}"
            );
            Ok(())
        },
    );
    steps.step(
        "a comment on lines (\\d+) to (\\d+) is started",
        |world, c, _| {
            await_popup(world, true)?;
            let heading = heading(world);
            expect!(
                heading == format!("Lines {}-{}", c[0], c[1]),
                "the heading reads {heading}"
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the user touched and held line (\\d+) of {Q}"),
        |world, c, _| {
            review_screen(world)?;
            pick(world, "Working tree")?;
            hold_line(world, &c[1], c[0].parse().unwrap_or(0))
        },
    );
    steps.step(
        &format!("the user taps line (\\d+) of {Q}"),
        |world, c, _| tap_line(world, &c[1], c[0].parse().unwrap_or(0)),
    );
    steps.step(
        &format!("a comment on line (\\d+) of {Q} is started"),
        |world, c, _| {
            await_popup(world, true)?;
            let Some(popup) = popup(world) else {
                fail!("no comment box");
            };
            let (path, first) = (
                world.text_of(popup, "path"),
                number(&world.read(popup, "first")),
            );
            expect!(
                path == c[1] && first.to_string() == c[0],
                "the comment is on {path} line {first}"
            );
            Ok(())
        },
    );
    steps.step(
        &format!("line (\\d+) of {Q} is no longer marked"),
        |world, _, _| {
            let line = range_line(world);
            expect!(
                line == -1 && !range_mark_shown(world),
                "the range still starts at {line}"
            );
            Ok(())
        },
    );
    steps.surface_step(&format!("the user selected (.+) of {Q}"), |world, c, _| {
        review_screen(world)?;
        let one = regex::Regex::new(r"^line (\d+)$").expect("a pattern");
        let range = regex::Regex::new(r"^lines (\d+) to (\d+)$").expect("a pattern");
        if let Some(m) = one.captures(&c[0]) {
            fake(world).pending_last = m[1].parse().unwrap_or(0);
        } else if let Some(m) = range.captures(&c[0]) {
            let first: i32 = m[1].parse().unwrap_or(0);
            fake(world).pending_last = m[2].parse().unwrap_or(0);
            hold_line(world, &c[1], first)?;
        } else {
            fail!("no selection reads {}", c[0]);
        }
        Ok(())
    });
    steps.step("the user starts a review comment", |world, _, _| {
        let last = fake(world).pending_last;
        tap_line(world, CART, last)?;
        await_popup(world, true)
    });
    steps.step(&format!("the comment is headed {Q}"), |world, c, _| {
        let heading = heading(world);
        expect!(heading == c[0], "the heading reads {heading}");
        Ok(())
    });
    steps.step("the user is writing a review comment", |world, _, _| {
        review_screen(world)?;
        tap_line(world, CART, 10)?;
        await_popup(world, true)?;
        write_note(world, "use the helper here")
    });
    steps.step("the user discards it", |world, _, _| {
        let Some(popup) = popup(world) else {
            fail!("no comment box");
        };
        let cancel = world.find_under(popup, |engine, item| {
            engine
                .to_js_string(&engine.read_by_name(item, "text"))
                .to_string()
                == "Cancel"
        });
        let Some(cancel) = cancel else {
            fail!(
                "the comment has no Cancel; the screen says: {}",
                world.texts().join(" | ")
            );
        };
        world.touch_item(cancel)?;
        await_popup(world, false)
    });
    steps.step("no comment is added to the draft", |world, _, _| {
        let comments = comments(world);
        expect!(
            comments.is_empty(),
            "the draft carries {}",
            show(&Value::Array(comments))
        );
        Ok(())
    });

    // Files the diff cannot show whole.
    steps.step(
        &format!("the thread changed the image {Q}"),
        |world, c, _| {
            let patch = binary_patch(&c[0]);
            fake(world).working_tree.push_str(&patch);
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} is listed as a non-text file"),
        |world, c, _| {
            file_of(world, &c[0])?;
            expect!(
                matches!(header_role(world, &c[0], "binary"), Js::Bool(true)),
                "{}",
                describe(world)
            );
            expect!(
                shows(world, "binary") || shows(world, "Binary"),
                "the screen says: {}",
                world.texts().join(" | ")
            );
            Ok(())
        },
    );
    steps.step("no diff rows are offered for it", |world, _, _| {
        expect!(
            line_rows(world, "assets/icon.png") == 0,
            "{}",
            describe(world)
        );
        Ok(())
    });
    steps.step(
        &format!("the patch of {Q} arrived truncated"),
        |world, c, _| {
            fake(world).file_partial = true;
            let patch = patch_of(&c[0], "rate", 3, 1);
            lazy_with(
                world,
                vec![json!({"path": c[0], "additions": 20, "deletions": 5})],
                &[(&c[0], patch)],
            );
            Ok(())
        },
    );
    steps.step("the rows that arrived are shown", |world, _, _| {
        file_of(world, CART)?;
        if state_of(world, CART) == "unloaded" {
            touch_header(world, CART)?;
        }
        world.wait_until(|w| line_rows(w, CART) > 0, describe)
    });
    steps.surface_step("the file is marked as a partial preview", |world, c, t| {
        if !reviewing(world) {
            return review_diff::marked_partial(world, c, t);
        }
        expect!(
            matches!(header_role(world, CART, "partial"), Js::Bool(true)),
            "{}",
            describe(world)
        );
        expect!(
            shows(world, "Partial diff preview"),
            "the screen says: {}",
            world.texts().join(" | ")
        );
        Ok(())
    });
    steps.step(
        "its added and removed counts still cover the whole file",
        |world, _, _| {
            let (added, removed) = (
                number(&header_role(world, CART, "additions")),
                number(&header_role(world, CART, "deletions")),
            );
            expect!(
                added == 20 && removed == 5,
                "the file counts +{added} -{removed}"
            );
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} has a diff of more than 400 rows"),
        |world, c, _| {
            let patch = patch_of(&c[0], "big", 450, 1);
            lazy_with(
                world,
                vec![json!({"path": c[0], "additions": 450, "deletions": 1})],
                &[(&c[0], patch)],
            );
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} says its diff is large and offers to load it"),
        |world, c, _| {
            world.item(&format!("diffFile-{}", c[0]))?;
            expect!(
                state_of(world, &c[0]) == "unloaded" && line_rows(world, &c[0]) == 0,
                "{}",
                describe(world)
            );
            expect!(
                shows(
                    world,
                    "This preview exceeds the size limit. Changes shown are incomplete. Totals include all changes."
                ),
                "the screen says: {}",
                world.texts().join(" | ")
            );
            Ok(())
        },
    );
    steps.step("the user asks to load the diff", |world, _, _| {
        touch_header(world, "src/big.ts")
    });
    steps.step(&format!("the rows of {Q} are shown"), |world, c, _| {
        let path = c[0].clone();
        world.wait_until(
            move |w| state_of(w, &path).is_empty() && line_rows(w, &path) > 400,
            describe,
        )
    });
    steps.step(
        &format!("the diff of {Q} could not be loaded"),
        |world, c, _| {
            fake(world).file_failures.insert(c[0].clone(), 1);
            let patch = patch_of(&c[0], "rate", 15, 1);
            lazy_with(
                world,
                vec![json!({"path": c[0], "additions": 15, "deletions": 1})],
                &[(&c[0], patch)],
            );
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} says the diff could not be loaded and to select the file to retry"),
        |world, c, _| {
            file_of(world, &c[0])?;
            if state_of(world, &c[0]) == "unloaded" {
                touch_header(world, &c[0])?;
            }
            let path = c[0].clone();
            world.wait_until(move |w| state_of(w, &path) == "error", describe)?;
            expect!(
                shows(world, "Could not load the diff. Select the file to retry."),
                "the screen says: {}",
                world.texts().join(" | ")
            );
            world.item("diffFileRetry").map(|_| ())
        },
    );
    steps.surface_step(&format!("the user selects {Q}"), |world, c, t| {
        if !reviewing(world) {
            return terminal::selects_terminal(world, c, t);
        }
        world.touch("diffFileRetry")?;
        world.sync()
    });
    steps.step(
        &format!("the diff of {Q} is asked for again"),
        |world, c, _| {
            let path = c[0].clone();
            world.wait_until(
                move |w| state_of(w, &path).is_empty() && line_rows(w, &path) > 0,
                describe,
            )?;
            let asks = fake(world)
                .asked
                .iter()
                .filter(|payload| payload["file"]["path"] == c[0].as_str())
                .count();
            expect!(asks >= 2, "the file was asked for {asks} times");
            Ok(())
        },
    );

    // A renamed file's header.
    steps.surface_step(&format!("the agent renamed {Q} to {Q}"), |world, c, t| {
        if !reviewing(world) {
            return timeline_details::agent_renamed(world, c, t);
        }
        fake(world).working_tree = rename_patch();
        Ok(())
    });
    steps.step(&format!("the header reads {Q} to {Q}"), |world, c, _| {
        let file = file_of(world, &c[1])?;
        let previous = diff(world, |d| d.previous_path(file).map(str::to_owned))
            .flatten()
            .unwrap_or_default();
        expect!(previous == c[0], "{}", describe(world));
        expect!(
            shows(world, &format!("{} → {}", c[0], c[1])),
            "the screen says: {}",
            world.texts().join(" | ")
        );
        Ok(())
    });

    // The file being looked at does not carry across sources or out of the diff.
    steps.step(
        &format!("the user selected {Q} in the changed files list of the latest turn"),
        |world, c, _| {
            review_screen(world)?;
            let path = c[0].clone();
            act(world, |t| t.focus_file(&path))?;
            let path = c[0].clone();
            world.wait_until(
                move |w| {
                    tab(w, |t| t.focus_path().to_owned()).as_deref() == Some(path.as_str())
                        && paths(w) == [path.clone()]
                },
                describe,
            )
        },
    );
    steps.step(
        &format!("the user selected {Q} in the changed files list"),
        |world, c, _| {
            review_screen(world)?;
            pick(world, "Working tree")?;
            let path = c[0].clone();
            act(world, |t| t.focus_file(&path))?;
            let path = c[0].clone();
            world.wait_until(
                move |w| tab(w, |t| t.focus_path().to_owned()).as_deref() == Some(path.as_str()),
                describe,
            )
        },
    );
    steps.step(
        &format!("the diff is read again and no longer contains {Q}"),
        |world, c, _| {
            expect!(c[0] == PRICE, "this step drops {PRICE}");
            fake(world).working_tree = patch_of(CART, "rate", 15, 1);
            choose_option(world, "diffReload")?;
            wait_loaded(world)
        },
    );
    steps.step(
        "no file is selected in the changed files list",
        |world, _, _| {
            world.wait_until(
                |w| tab(w, |t| t.focus_path().is_empty()).unwrap_or(false),
                |w| {
                    format!(
                        "{} is still selected; {}",
                        tab(w, |t| t.focus_path().to_owned()).unwrap_or_default(),
                        describe(w)
                    )
                },
            )
        },
    );

    // Refreshing from the review menu (the Android phone is another file's).
    steps.step("the user opens the review menu", |world, _, _| {
        world.touch("diffOptions")?;
        world.sync()
    });
    steps.step(
        "the user is offered to refresh the current diff",
        |world, _, _| {
            let reload = world.item("diffReload")?;
            let label = world.text_of(reload, "text");
            expect!(
                label == "Reload",
                "the menu offers {}",
                world.texts().join(" | ")
            );
            Ok(())
        },
    );

    // The header's totals and the comments waiting in the draft.
    steps.step("the diff adds 12 lines and removes 4", |world, _, _| {
        fake(world).working_tree = patch_of(CART, "rate", 12, 4);
        Ok(())
    });
    steps.step(
        &format!("the draft for {Q} carries two review comments"),
        |world, _, _| {
            review_screen(world)?;
            pick(world, "Working tree")?;
            for (first, last, note) in [(2, 3, "first"), (5, 6, "second")] {
                let comment = tab_object(world).and_then(|tab| {
                    ThreadDiff::update(world.engine(), tab, |t| {
                        t.comment(CART, "new", first, last, note)
                    })
                    .flatten()
                });
                let Some(comment) = comment else {
                    fail!("no comment on lines {first}-{last}; {}", describe(world));
                };
                world.dispatch("composer.reviewComment.add", comment)?;
            }
            world.wait_until(
                |w| comments(w).len() == 2,
                |w| format!("the draft carries {}", show(&Value::Array(comments(w)))),
            )
        },
    );
    steps.step("the user looks at the review header", |world, _, _| {
        world.item("diffPanel").map(|_| ())
    });
    steps.step(
        &format!("the header shows (\\d+) added, (\\d+) removed and {Q}"),
        |world, c, _| {
            let (added, removed) =
                diff(world, |d| (d.additions(), d.deletions())).unwrap_or_default();
            expect!(
                added.to_string() == c[0] && removed.to_string() == c[1],
                "{}",
                describe(world)
            );
            expect!(
                shows(world, &format!("+{}", c[0])) && shows(world, &format!("−{}", c[1])),
                "the screen says: {}",
                world.texts().join(" | ")
            );
            let count = world.item("diffCommentCount")?;
            let counted = world.text_of(count, "text");
            expect!(counted == c[2], "the header counts {counted}");
            Ok(())
        },
    );

    // A diff read before, read again over a failure.
    steps.step(
        "the user reviewed the latest turn earlier",
        |world, _, _| {
            review_screen(world)?;
            expect!(status(world) == "ready", "{}", describe(world));
            let seen = paths(world);
            let lines = patch_lines(world);
            expect!(
                !lines.is_empty(),
                "the diff drew no patch lines; {}",
                describe(world)
            );
            fake(world).seen_paths = seen;
            fake(world).seen_lines = lines;
            // And left it for the thread, as "earlier" says.
            world.back()?;
            world.wait_until(
                |w| w.find("diffPanel").is_none(),
                |_| "the diff to close".into(),
            )
        },
    );
    steps.step("reading the diff now fails with a reason", |world, _, _| {
        fake(world).fail_turn_diff = true;
        Ok(())
    });
    steps.step("the earlier diff is still shown below", |world, _, _| {
        let seen = fake(world).seen_paths.clone();
        let lines = fake(world).seen_lines.clone();
        expect!(
            status(world) == "ready" && paths(world) == seen && patch_lines(world) == lines,
            "{}; it had the lines {lines:?}",
            describe(world)
        );
        world.item("diffRows").map(|_| ())
    });
    steps.step("the earlier diff is shown", |world, _, _| {
        let seen = fake(world).seen_paths.clone();
        let lines = fake(world).seen_lines.clone();
        world.wait_until(
            move |w| status(w) == "ready" && paths(w) == seen && patch_lines(w) == lines,
            describe,
        )?;
        world.item("diffRows").map(|_| ())
    });
    steps.step("the user is told it may be out of date", |world, _, _| {
        world.wait_until(
            |w| w.find("diffStale").is_some_and(|s| w.flag(s, "visible")),
            describe,
        )?;
        let stale = world.item("diffStale")?;
        let text = world.text_of(stale, "text");
        expect!(text.contains("may be out of date"), "{text}");
        Ok(())
    });
    steps.step(
        "the user is told the review is unavailable and why",
        |world, _, _| {
            world.wait_until(
                |w| w.find("diffStale").is_some_and(|s| w.flag(s, "visible")),
                describe,
            )?;
            let stale = world.item("diffStale")?;
            let text = world.text_of(stale, "text");
            expect!(
                text.contains("Review unavailable")
                    && text.contains("the checkpoint diffs are busy"),
                "{text}"
            );
            Ok(())
        },
    );
}
