//! Find in the open thread (features/threads/search.feature, "Find in
//! thread"): the default shell's window over a thread, its find bar typed in
//! and its keys pressed, and an MC that finds as HalC2.ThreadFind does. A
//! scenario's thread says "deploy step <n>" once in each message that
//! mentions it, so the nth match is the one marked over "step <n>".

use hal_c2_shell::controllers::palette::Palette;
use hal_c2_shell::controllers::threads;
use hal_c2_shell::thread_view::find_text;
use hal_c2_shell::thread_view::timeline::Timeline;
use ljos::prelude::{ObjectId, Value as Qml};
use serde_json::{Value, json};

use super::stream::{
    FakeStreams, add_item, change, change_quietly, describe, iso, look, now, read, seed_turns,
    sent_since,
};
use super::{palette, stage, thread_menu, thread_search};
use crate::brick::{self, Brick};
use crate::fake_mc::{FakeMc, Rpc};
use crate::harness::{Outcome, Q, Steps, text};
use crate::world::World;
use crate::{expect, fail};

const METHOD: &str = "orchestration.searchThread";

/// What the MC was asked to find, the client's look at whether it can (an
/// empty query) left out, and the index each answer gave.
#[derive(Default)]
struct FakeFinds {
    /// An MC from before it could.
    old: bool,
    /// Every call, the look included.
    calls: usize,
    asked: Vec<(String, Value)>,
    answered: Vec<i64>,
}

#[derive(Default)]
struct Finding {
    /// Turn items by the mention they make, from 1.
    mentions: Vec<String>,
    /// Where the selected match was drawn, or the view's contentY.
    y: f64,
    /// The first match, before the user pressed next.
    first: i64,
    /// Frames sent and asks made before the step.
    before: usize,
}

fn finding(world: &mut World) -> &mut Finding {
    world.part::<Finding>()
}

/// Every message of `thread` in order: its id, its run and what it shows.
fn messages(mc: &mut FakeMc, thread: &str) -> Vec<(String, Value, String)> {
    let entities = mc.part::<FakeStreams>().threads.get(thread);
    let mut items: Vec<&Value> = entities
        .into_iter()
        .flatten()
        .filter(|(key, item)| {
            key.starts_with("turn-item\n")
                && (item["type"] == "user_message" || item["type"] == "assistant_message")
        })
        .map(|(_, item)| item)
        .collect();
    items.sort_by_key(|item| item["ordinal"].as_i64());
    items
        .into_iter()
        .map(|item| {
            let shown = text(&item["text"]).replace("**", "");
            (text(&item["id"]), item["runId"].clone(), shown)
        })
        .collect()
}

fn answer(mc: &mut FakeMc, rpc: &Rpc) {
    let query = text(&rpc.payload["query"]);
    let mut matches = Vec::new();
    let mut start = 0;
    for (id, run, shown) in messages(mc, &text(&rpc.payload["threadId"])) {
        let count = find_text::matches(&shown, &query).len();
        if rpc.payload["start"]["entryId"] == json!(id) {
            let occurrence = rpc.payload["start"]["occurrence"].as_u64().unwrap_or(0);
            start = matches.len() + count.min(occurrence as usize);
        }
        matches.extend(
            (0..count)
                .map(|occurrence| json!({"entryId": id, "runId": run, "occurrence": occurrence})),
        );
    }
    let total = matches.len() as i64;
    let offset = rpc.payload["offset"].as_i64().unwrap_or(0);
    let index = if total == 0 {
        0
    } else {
        (start as i64 + offset).rem_euclid(total)
    };
    let found = matches.get(index as usize).cloned().unwrap_or(Value::Null);
    let seq = mc.part::<FakeStreams>().seq;
    mc.part::<FakeFinds>().answered.push(index);
    mc.reply(
        rpc,
        json!({"snapshotSequence": seq, "totalMatches": total, "activeIndex": index, "match": found}),
    );
}

fn extension(mc: &mut FakeMc) {
    mc.on_rpc(METHOD, |mc, rpc| {
        mc.part::<FakeFinds>().calls += 1;
        if mc.part::<FakeFinds>().old {
            mc.refuse(rpc, &format!("{METHOD} is not served by this MC yet"));
            return Ok(());
        }
        if text(&rpc.payload["query"]).trim().is_empty() {
            mc.refuse(
                rpc,
                "Invalid find: the query must be 1 to 200 characters, and its place a match's.",
            );
            return Ok(());
        }
        let asked = (rpc.environment.clone(), rpc.payload.clone());
        mc.part::<FakeFinds>().asked.push(asked);
        if mc.holding("finds") {
            let rpc = rpc.clone();
            mc.defer(move |mc| answer(mc, &rpc));
        } else {
            answer(mc, rpc);
        }
        Ok(())
    });
}

// The thread.

/// A thread `id` of `turns` settled turns with `calls` tool calls each, and
/// the ids of its items from the first turn's question on, by turn: the
/// question, the calls, the answer.
fn seed(world: &mut World, id: &str, turns: i64, calls: i64) -> Outcome<Vec<Vec<String>>> {
    let environment = world.mc.environment_id.clone();
    let fake = world.mc.part::<FakeStreams>();
    fake.thread = id.to_owned();
    fake.environment = environment;
    let base = fake.ordinal;
    seed_turns(world, turns, calls)?;
    Ok((0..turns)
        .map(|turn| {
            let run = base + turn * (calls + 3) + 1;
            let mut items = vec![format!("user_message:{}", run + 1)];
            items.extend((1..=calls).map(|n| format!("command_execution:{}", run + 1 + n)));
            items.push(format!("assistant_message:{}", run + calls + 2));
            items
        })
        .collect())
}

/// The item says `said`, as the agent, before anyone followed the thread.
fn say(world: &mut World, item: &str, said: &str) -> Outcome {
    let fields = json!({"type": "assistant_message", "text": said});
    change_quietly(world, "turn-item", item, json!({"s": fields}), true)
}

/// Text that fills a good part of a view.
fn filling(paragraphs: usize) -> String {
    "\n\nMore of the answer, on nothing anyone looks for here.".repeat(paragraphs)
}

/// The answer that makes the next mention; `item` is it.
fn mention(world: &mut World, item: &str, paragraphs: usize) -> Outcome {
    finding(world).mentions.push(item.to_owned());
    let n = finding(world).mentions.len();
    say(
        world,
        item,
        &format!("deploy step {n} is done.{}", filling(paragraphs)),
    )
}

/// The thread `id` of this MC is open, from what the MC has of it.
fn open(world: &mut World, id: &str) -> Outcome {
    let project = world.mc.projects.keys().next().cloned().unwrap_or_default();
    let row = thread_menu::thread(id, "Ship it", &project, &iso(now()));
    world.mc.threads.insert(id.to_owned(), row.clone());
    world.mc.send_row(id, &row);
    world.sync()?;
    let key = format!("{}:{id}", world.mc.environment_id);
    look(world, &key, true)
}

fn window(world: &mut World) -> Outcome<Brick> {
    if let Some(brick) = world.part::<brick::Shown>().0 {
        return Ok(brick);
    }
    let brick = stage::shell_window(world, "default")?;
    world.wait_for_with(
        move |w| rows(w, brick).is_ok_and(|rows| real(w, rows, "contentHeight") > 0.0),
        |w| format!("the window to draw the thread; {}", describe(w)),
    )?;
    Ok(brick)
}

/// `count` mentions, one in each answer of a thread that is higher than the
/// window, open at its end.
fn mentioned(world: &mut World, count: i64) -> Outcome {
    let turns = seed(world, "thread-ship", count, 0)?;
    for turn in turns {
        mention(world, &turn[1], 12)?;
    }
    open(world, "thread-ship")
}

// The window.

fn real(world: &World, item: ObjectId, name: &str) -> f64 {
    match world.engine().read_by_name(item, name) {
        Qml::Real(n) => n,
        Qml::Int(n) => f64::from(n),
        _ => 0.0,
    }
}

/// The open thread's list.
fn rows(world: &World, brick: Brick) -> Outcome<ObjectId> {
    let timeline = brick.item(world, "threadTimeline")?;
    match brick.find_under(world, timeline, "timelineRows")? {
        Some(rows) => Ok(rows),
        None => fail!("the thread has no rows"),
    }
}

/// An item's edges in the window: left, top, right, bottom.
fn edges(world: &World, brick: Brick, item: ObjectId) -> Outcome<(f64, f64, f64, f64)> {
    let (left, top) = brick.at(world, item, 0.0, 0.0)?;
    let (right, bottom) = brick.at(world, item, 1.0, 1.0)?;
    Ok((left, top, right, bottom))
}

/// The edges of the visible items named `name`.
fn marks(world: &World, brick: Brick, name: &str) -> Outcome<Vec<(f64, f64, f64, f64)>> {
    let mut found = Vec::new();
    while let Some(item) = brick.find_visible_nth(world, name, found.len())? {
        found.push(edges(world, brick, item)?);
    }
    Ok(found)
}

fn covers(mark: (f64, f64, f64, f64), (x, y): (f64, f64)) -> bool {
    mark.0 <= x && x <= mark.2 && mark.1 <= y && y <= mark.3
}

/// Where the thread draws `pattern`.
fn drawn(world: &World, brick: Brick, pattern: &str) -> Outcome<(f64, f64)> {
    let rows = rows(world, brick)?;
    brick.text_point(world, rows, "markdownProse", pattern)
}

/// The one selected mark lies over `pattern` and in the thread's view; its
/// top.
fn selected_over(world: &World, brick: Brick, pattern: &str) -> Outcome<f64> {
    let selected = marks(world, brick, "findMatchSelected")?;
    expect!(
        selected.len() == 1,
        "{} matches are drawn as the selected one: {selected:?}",
        selected.len()
    );
    let place = drawn(world, brick, pattern)?;
    expect!(
        covers(selected[0], place),
        "the selected match is marked at {:?}, and {pattern} is at {place:?}",
        selected[0]
    );
    let (_, top, _, bottom) = edges(world, brick, rows(world, brick)?)?;
    expect!(
        selected[0].1 >= top && selected[0].3 <= bottom,
        "the selected match is at {:?}, outside the view from {top} to {bottom}",
        selected[0]
    );
    Ok(selected[0].1)
}

fn step_pattern(n: i64) -> String {
    format!("deploy step {n}\\b")
}

fn count(world: &World, brick: Brick) -> String {
    match brick.find_visible(world, "findCount") {
        Ok(Some(label)) => brick.text_of(world, label, "text"),
        _ => String::new(),
    }
}

fn state(world: &World) -> Value {
    world.state("threadFind")
}

fn wait_count(world: &mut World, brick: Brick, wanted: &str) -> Outcome {
    let wanted = wanted.to_owned();
    world.wait_for_with(
        |w| count(w, brick) == wanted,
        |w| {
            format!(
                "the find bar to show \"{wanted}\"; it shows \"{}\", from {}",
                count(w, brick),
                state(w)
            )
        },
    )
}

/// The bar shows `wanted` ("28/30"), and that mention is the one marked.
fn wait_match(world: &mut World, brick: Brick, wanted: &str) -> Outcome {
    wait_count(world, brick, wanted)?;
    let n = wanted
        .split_once('/')
        .and_then(|(n, _)| n.parse().ok())
        .unwrap_or(0);
    let pattern = step_pattern(n);
    world.wait_for_with(
        |w| selected_over(w, brick, &pattern).is_ok(),
        |w| {
            let why = selected_over(w, brick, &pattern).err();
            format!(
                "match {n} to be shown: {}",
                why.map_or(String::new(), |f| f.0)
            )
        },
    )
}

fn wait_field(world: &mut World, brick: Brick) -> Outcome {
    world.wait_for("the find bar's field to have the keyboard", move |w| {
        brick.focused_named(w, "findField").unwrap_or(false)
    })
}

/// The user presses mod+f and types `query`.
fn find(world: &mut World, query: &str) -> Outcome<Brick> {
    let brick = window(world)?;
    brick.press(world, "mod+f")?;
    wait_field(world, brick)?;
    world.type_text(query)?;
    Ok(brick)
}

fn asked(world: &World) -> usize {
    world.mc.peek::<FakeFinds>().map_or(0, |f| f.asked.len())
}

/// The bar at match `wanted` ("3/5") of `query`, which each of a thread's
/// messages says once.
fn at_match(world: &mut World, wanted: &str, query: &str) -> Outcome<Brick> {
    let Some((n, total)) = wanted.split_once('/') else {
        fail!("{wanted} is no match of how many");
    };
    let (n, total): (i64, i64) = (n.parse().unwrap_or(0), total.parse().unwrap_or(0));
    mentioned(world, total)?;
    let brick = find(world, query)?;
    world.wait_for_with(
        |w| state(w)["index"].is_number(),
        |w| format!("an answer; {}", state(w)),
    )?;
    let index = state(world)["index"].as_i64().unwrap_or(0);
    for _ in 0..(n - index).rem_euclid(total) {
        brick.press(world, "return")?;
    }
    wait_match(world, brick, wanted)?;
    Ok(brick)
}

/// Whether the palette, as the user types `query`, lists `title`.
fn palette_lists(world: &mut World, title: &str) -> Outcome<bool> {
    thread_search::search(world, title)?;
    world.with::<Palette, _>(|p, _| {
        (0..p.count()).any(|row| p.shown_at(row).is_some_and(|(shown, _)| shown == title))
    })
}

fn row_of(world: &World, id: &str) -> bool {
    read(world, |t: &Timeline| t.index_of(id).is_some()).unwrap_or(false)
}

/// The pages of earlier turns asked for since the step noted `before`.
fn pages(world: &mut World) -> usize {
    let before = finding(world).before;
    sent_since(world, before, "more").len()
}

pub fn register(steps: &mut Steps) {
    steps.extension(extension);

    // The bar.
    steps.step(
        &format!("the open thread mentions {Q} (\\d+) times"),
        |world, c, _| {
            expect!(c[0] == "deploy", "the thread says deploy, not {}", c[0]);
            let count: usize = c[1].parse().unwrap_or(0);
            let turns = seed(world, "thread-ship", count as i64, 0)?;
            for (i, turn) in turns.iter().enumerate() {
                // The last three are in view, under the end of the long one
                // before them.
                let paragraphs = if i + 4 == count { 24 } else { 0 };
                mention(world, &turn[1], paragraphs)?;
            }
            open(world, "thread-ship")
        },
    );
    steps.step(
        "the (\\d+)th mention is the first one in or below the visible part of the thread",
        |world, c, _| {
            let n: i64 = c[0].parse().unwrap_or(0);
            let brick = window(world)?;
            let (_, top, _, bottom) = edges(world, brick, rows(world, brick)?)?;
            let before = drawn(world, brick, &step_pattern(n - 1))?.1;
            let first = drawn(world, brick, &step_pattern(n))?.1;
            expect!(
                before < top && first > top && first < bottom,
                "mention {} is at {before} and mention {n} at {first}, with the view from {top} to {bottom}",
                n - 1
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the user presses mod\\+f and types {Q}"),
        |world, c, _| find(world, &c[0]).map(|_| ()),
    );
    steps.step(
        &format!("the find bar shows {Q} and the (\\d+)th mention is highlighted"),
        |world, c, _| {
            let brick = window(world)?;
            expect!(
                c[0].starts_with(&format!("{}/", c[1])),
                "{} is not match {}",
                c[0],
                c[1]
            );
            wait_match(world, brick, &c[0])?;
            // The next one is marked too, as one that is not selected.
            let n: i64 = c[1].parse().unwrap_or(0);
            let next = drawn(world, brick, &step_pattern(n + 1))?;
            let others = marks(world, brick, "findMatch")?;
            expect!(
                others.iter().any(|mark| covers(*mark, next)),
                "match {} is not marked at {next:?}: {others:?}",
                n + 1
            );
            Ok(())
        },
    );
    steps.step(&format!("the find bar shows {Q}"), |world, c, _| {
        let brick = window(world)?;
        wait_match(world, brick, &c[0])
    });
    steps.step(&format!("the find bar shows {Q} for {Q}"), |world, c, _| {
        at_match(world, &c[0], &c[1]).map(|_| ())
    });
    steps.step(
        "the user goes to the (next|previous) match(?: (three times))?",
        |world, c, _| {
            let brick = window(world)?;
            let times = if c[1].is_empty() { 1 } else { 3 };
            let key = if &c[0] == "next" {
                "return"
            } else {
                "shift+return"
            };
            for _ in 0..times {
                expect!(brick.press(world, key)?, "nothing took {key}");
            }
            Ok(())
        },
    );

    // Presses while an answer is out.
    steps.step("the selected match is still loading", |world, _, _| {
        mentioned(world, 9)?;
        world.mc.hold("finds");
        find(world, "deploy")?;
        world.wait_for("the search to be sent", |w| asked(w) == 1)
    });
    steps.step(
        "the find bar lands three matches further on",
        |world, _, _| {
            let brick = window(world)?;
            expect!(asked(world) == 1, "{} searches are out", asked(world));
            expect!(
                count(world, brick).is_empty(),
                "the bar shows {} with nothing answered",
                count(world, brick)
            );
            world.mc.answer_held();
            world.wait_for("the presses to be sent", |w| asked(w) > 1)?;
            let first = world.mc.part::<FakeFinds>().answered[0];
            wait_match(world, brick, &format!("{}/9", (first + 3) % 9 + 1))?;
            world.sync()?;
            let asked = &world.mc.part::<FakeFinds>().asked;
            expect!(
                asked.len() == 2 && asked[1].1["offset"] == 3,
                "three presses were asked for as {asked:?}"
            );
            Ok(())
        },
    );

    // The palette.
    steps.step(
        &format!("the user chooses {Q} in the command palette"),
        |world, c, _| {
            mentioned(world, 3)?;
            window(world)?;
            let listed = palette_lists(world, &c[0])?;
            expect!(listed, "the palette does not offer \"{}\"", c[0]);
            let title = c[0].clone();
            palette::act(world, move |p, engine| {
                let row = (0..p.count())
                    .find(|&row| p.shown_at(row).is_some_and(|(shown, _)| shown == title));
                row.map(|row| p.run(engine, row))
            })?;
            world.sync()
        },
    );
    steps.step("the find bar opens on the open thread", |world, _, _| {
        let brick = window(world)?;
        wait_field(world, brick)?;
        let shown = brick.find_visible(world, "findBar")?;
        expect!(shown.is_some(), "the find bar is not shown");
        let open = threads::active(world.engine());
        let of = text(&state(world)["threadKey"]);
        expect!(
            of == open && open.ends_with(":thread-ship"),
            "it finds in {of}, and {open} is open"
        );
        Ok(())
    });

    // An MC from before it could.
    steps.step(
        "the environment's MC cannot search within a thread",
        |world, _, _| {
            world.mc.part::<FakeFinds>().old = true;
            Ok(())
        },
    );
    steps.step("the user presses mod\\+f in a thread", |world, _, _| {
        mentioned(world, 3)?;
        let brick = window(world)?;
        brick.press(world, "mod+f")?;
        wait_field(world, brick)
    });
    steps.step("the user is told the MC needs updating", |world, _, _| {
        let brick = window(world)?;
        let told = "This environment cannot find text in a thread yet. Update HAL-C2 on it to search here.";
        let problem = move |w: &World| match brick.find_visible(w, "findProblem") {
            Ok(Some(label)) => brick.text_of(w, label, "text"),
            _ => String::new(),
        };
        world.wait_for_with(
            |w| problem(w) == told,
            |w| format!("the bar to say so; it says \"{}\"", problem(w)),
        )?;
        // It is not asked again for what is typed.
        world.type_text("deploy")?;
        world.advance(300)?;
        brick.press(world, "return")?;
        world.sync()?;
        let calls = world.mc.part::<FakeFinds>().calls;
        expect!(calls == 1, "the MC was asked {calls} times");
        let shown = problem(world);
        expect!(shown == told, "with text typed the bar says \"{shown}\"");
        Ok(())
    });
    steps.step(
        &format!("the command palette does not offer {Q}"),
        |world, c, _| {
            let listed = palette_lists(world, &c[0])?;
            expect!(!listed, "the palette offers \"{}\"", c[0]);
            Ok(())
        },
    );

    // A match in earlier turns.
    steps.step(
        "the open thread's earliest turns are not loaded and one of them is collapsed",
        |world, _, _| {
            // Four windows of turns; the match is in the third from the end.
            let turns = seed(world, "thread-ship", 80, 8)?;
            mention(world, &turns[30][3], 0)?;
            open(world, "thread-ship")?;
            window(world)?;
            let note = finding(world).mentions[0].clone();
            expect!(!row_of(world, &note), "the turn is loaded already");
            Ok(())
        },
    );
    steps.step(
        "the user goes to a match in that collapsed turn",
        |world, _, _| {
            world.mc.hold("pages");
            finding(world).before = world.mc.part::<FakeStreams>().sent.len();
            let brick = find(world, "deploy")?;
            wait_count(world, brick, "1/1")
        },
    );
    steps.step(
        "earlier history loads until the turn is there",
        |world, _, _| {
            let note = finding(world).mentions[0].clone();
            for page in 1..=2 {
                world.wait_for_with(
                    |w| {
                        let before = w.peek_part::<Finding>().map_or(0, |f| f.before);
                        let sent = w.mc.peek::<FakeStreams>().map_or(&[][..], |f| &f.sent);
                        sent.iter()
                            .skip(before)
                            .filter(|f| f["t"] == "more")
                            .count()
                            >= page
                    },
                    |w| format!("page {page} to be asked for; {}", w.state("threadFind")),
                )?;
                // One is out at a time.
                world.advance(300)?;
                world.sync()?;
                let asked = pages(world);
                expect!(asked == page, "{asked} pages are asked for, not {page}");
                expect!(!row_of(world, &note), "the turn is there already");
                world.mc.answer_held();
                world.mc.hold("pages");
            }
            world.wait_for_with(
                |w| row_of(w, &note),
                |w| format!("the turn to be there; {}", w.state("threadFind")),
            )?;
            world.advance(300)?;
            world.sync()?;
            let asked = pages(world);
            expect!(asked == 2, "it went on to page {asked}");
            Ok(())
        },
    );
    steps.step(
        "the turn unfolds and the thread scrolls to the match, in the normal timeline",
        |world, _, _| {
            let brick = window(world)?;
            wait_match(world, brick, "1/1")?;
            let note = finding(world).mentions[0].clone();
            expect!(row_of(world, &note), "the turn is folded");
            let rows = rows(world, brick)?;
            expect!(
                world.engine().read_by_name(rows, "following") != Qml::Bool(true),
                "the view follows the end"
            );
            Ok(())
        },
    );

    // Markdown.
    steps.step(&format!("a message has {Q} in Markdown"), |world, c, _| {
        let turns = seed(world, "thread-ship", 1, 0)?;
        say(world, &turns[0][1], &c[0])?;
        open(world, "thread-ship")
    });
    steps.step(&format!("the user finds {Q}"), |world, c, _| {
        find(world, &c[0]).map(|_| ())
    });
    steps.step("the message counts as one match", |world, _, _| {
        let brick = window(world)?;
        wait_count(world, brick, "1/1")?;
        world.wait_for_with(
            |w| selected_over(w, brick, "deploy now").is_ok(),
            |w| {
                let why = selected_over(w, brick, "deploy now").err();
                format!("it to be marked: {}", why.map_or(String::new(), |f| f.0))
            },
        )?;
        // From its first word to its last, across where the bold ends.
        let mark = marks(world, brick, "findMatchSelected")?[0];
        let now = drawn(world, brick, "now")?;
        expect!(
            covers(mark, now),
            "{mark:?} does not reach \"now\" at {now:?}"
        );
        let others = marks(world, brick, "findMatch")?;
        expect!(others.is_empty(), "there are other marks: {others:?}");
        Ok(())
    });

    // Text that comes while a match is selected.
    steps.step(
        &format!("the agent writes {Q} in a message before the selected match"),
        |world, c, _| {
            let brick = window(world)?;
            let y = selected_over(world, brick, &step_pattern(3))?;
            finding(world).y = y;
            finding(world).before = asked(world);
            let first = finding(world).mentions[0].clone();
            let more = format!("\n\nThen {} again.{}", c[0], filling(6));
            change(world, "turn-item", &first, json!({"a": {"text": more}}))
        },
    );
    steps.step(
        "the selected match stays the one the user was on",
        |world, _, _| {
            let brick = window(world)?;
            let before = finding(world).before;
            world.wait_for("the thread to be counted again", |w| asked(w) > before)?;
            world.sync()?;
            world.advance(300)?;
            let was = finding(world).y;
            let y = selected_over(world, brick, &step_pattern(3))?;
            expect!((y - was).abs() < 1.5, "it moved from {was} to {y}");
            Ok(())
        },
    );
    steps.step("the count grows to (\\d+)", |world, c, _| {
        let brick = window(world)?;
        wait_count(world, brick, &format!("4/{}", c[0]))?;
        // Still on it, though it is another number now.
        selected_over(world, brick, &step_pattern(3)).map(|_| ())
    });

    // Closing.
    steps.step(
        "the user went to a match in a turn that was collapsed",
        |world, _, _| {
            let turns = seed(world, "thread-ship", 14, 8)?;
            mention(world, &turns[3][3], 0)?;
            open(world, "thread-ship")?;
            let brick = window(world)?;
            let note = finding(world).mentions[0].clone();
            expect!(!row_of(world, &note), "the turn is not collapsed");
            brick.click(world, "input")?;
            world.wait_for("the composer to have the keyboard", move |w| {
                brick.focused_named(w, "input").unwrap_or(false)
            })?;
            find(world, "deploy")?;
            wait_match(world, brick, "1/1")?;
            world.advance(300)?;
            let rows = rows(world, brick)?;
            finding(world).y = real(world, rows, "contentY");
            Ok(())
        },
    );
    steps.step("the user closes the find bar", |world, _, _| {
        let brick = window(world)?;
        expect!(brick.press(world, "escape")?, "nothing took Escape");
        world.wait_for("the find bar to close", move |w| {
            matches!(brick.find_visible(w, "findBar"), Ok(None))
        })
    });
    steps.step(
        "the thread stays where it is and the turn stays open",
        |world, _, _| {
            let brick = window(world)?;
            let note = finding(world).mentions[0].clone();
            let was = finding(world).y;
            let stays = move |world: &mut World, when: &str| -> Outcome {
                world.advance(300)?;
                world.sync()?;
                let list = rows(world, brick)?;
                let y = real(world, list, "contentY");
                expect!((y - was).abs() < 1.5, "it went from {was} to {y} {when}");
                expect!(row_of(world, &note), "the turn is folded {when}");
                Ok(())
            };
            stays(world, "as the bar closed")?;
            for name in ["findMatch", "findMatchSelected"] {
                let left = marks(world, brick, name)?;
                expect!(left.is_empty(), "matches are still marked: {left:?}");
            }
            expect!(
                brick.focused_named(world, "input")?,
                "the composer, where it was, does not have the keyboard back"
            );
            // Nor does it leave when the thread goes on.
            let asked_before = asked(world);
            super::stream::add_item(
                world,
                "assistant_message",
                json!({"text": format!("deploy again{}", filling(8))}),
            )?;
            world.advance(1500)?;
            stays(world, "as the agent wrote")?;
            expect!(asked(world) == asked_before, "a closed bar searches");
            Ok(())
        },
    );

    // Another thread.
    steps.step(
        &format!("the user is finding {Q} and last read {Q} far from its matches"),
        |world, c, _| {
            let turns = seed(world, &c[1], 20, 0)?;
            for (i, turn) in turns.iter().enumerate() {
                if i < 3 {
                    mention(world, &turn[1], 6)?;
                } else {
                    say(world, &turn[1], &filling(6))?;
                }
            }
            open(world, &c[1])?;
            let brick = window(world)?;
            let last = drawn(world, brick, &step_pattern(3));
            expect!(last.is_err(), "its last match is drawn at {last:?}");
            let turns = seed(world, "thread-other", 2, 0)?;
            for turn in turns {
                say(world, &turn[1], &format!("{} it", c[0]))?;
            }
            open(world, "thread-other")?;
            find(world, &c[0])?;
            wait_count(world, brick, "1/2")
        },
    );
    steps.step(
        &format!("the user switches to thread {Q}(?: on {Q})?"),
        |world, c, _| {
            let environment = if c[1].is_empty() {
                world.mc.environment_id.clone()
            } else {
                c[1].clone()
            };
            look(world, &format!("{environment}:{}", c[0]), true)
        },
    );
    steps.step(
        &format!(
            "the thread scrolls to its selected match of {Q}, not to where the user last read"
        ),
        |world, c, _| {
            let brick = window(world)?;
            // The last of the three, nearest to where the thread opens.
            wait_match(world, brick, "3/3")?;
            let query = text(&state(world)["query"]);
            expect!(query == c[0], "it is finding \"{query}\"");
            world.advance(500)?;
            selected_over(world, brick, &step_pattern(3)).map(|_| ())
        },
    );

    // Another environment.
    steps.step(
        &format!("the user is finding {Q} in thread {Q} on {Q}"),
        |world, c, _| {
            // "home" is the window's own MC.
            expect!(c[2] == "home", "no search starts on {}", c[2]);
            let project = world.mc.projects.keys().next().cloned().unwrap_or_default();
            world.mc.join_named("work");
            let row = thread_menu::thread(&c[1], "Ship it", &project, &iso(now()));
            world.mc.send_peer_row("work", &c[1], &row);
            let turns = seed(world, &c[1], 4, 0)?;
            for turn in turns {
                mention(world, &turn[1], 6)?;
            }
            open(world, &c[1])?;
            let brick = find(world, &c[0])?;
            world.wait_for("the matches to be counted", move |w| {
                count(w, brick).ends_with("/4")
            })?;
            // And one more answer is on its way.
            world.mc.hold("finds");
            let before = asked(world);
            brick.press(world, "return")?;
            world.wait_for("the next search to be sent", move |w| asked(w) > before)
        },
    );
    steps.step(
        &format!("the find bar no longer shows the search from {Q}"),
        |world, _, _| {
            let brick = window(world)?;
            let afresh = move |world: &World| -> Outcome {
                let Some(field) = brick.find_visible(world, "findField")? else {
                    fail!("the find bar is not shown");
                };
                let typed = brick.text_of(world, field, "text");
                expect!(typed.is_empty(), "the field still says \"{typed}\"");
                let shown = count(world, brick);
                expect!(shown.is_empty(), "the bar still shows {shown}");
                for name in ["findMatch", "findMatchSelected"] {
                    let left = marks(world, brick, name)?;
                    expect!(left.is_empty(), "matches are still marked: {left:?}");
                }
                Ok(())
            };
            world.wait_for_with(
                |w| afresh(w).is_ok(),
                |w| afresh(w).err().map_or(String::new(), |f| f.0),
            )?;
            // Nor once the answer from there comes.
            world.mc.answer_held();
            world.sync()?;
            world.advance(1500)?;
            afresh(world)?;
            let on_work: Vec<_> = world
                .mc
                .part::<FakeFinds>()
                .asked
                .iter()
                .filter(|(environment, _)| environment == "work")
                .cloned()
                .collect();
            expect!(on_work.is_empty(), "\"work\" was asked for {on_work:?}");
            Ok(())
        },
    );

    // Every environment's messages (features/mc/orchestration/search.feature),
    // which the desktop searches in the palette.
    steps.step(&format!("a message reads {Q}"), |world, c, _| {
        if !world.client_ready() {
            world.connect()?;
        }
        let project = world.mc.projects.keys().next().cloned().unwrap_or_default();
        let row = thread_menu::thread("thread-said", "Rollout", &project, &iso(now()));
        world.mc.threads.insert("thread-said".into(), row.clone());
        world.mc.send_row("thread-said", &row);
        let environment = world.mc.environment_id.clone();
        palette::say_on(&mut world.mc, &environment, "thread-said", &c[0]);
        world.sync()
    });
    steps.step(
        &format!("the user searches messages for {Q} without a full-text index"),
        |world, c, _| thread_search::search(world, &c[0]),
    );
    steps.step(
        &format!("the results include {Q} with its original punctuation"),
        |world, c, _| {
            let listed: Vec<(String, String)> = world.with::<Palette, _>(|p, _| {
                (0..p.count())
                    .filter(|&row| p.kind_at(row) == "thread")
                    .filter_map(|row| p.shown_at(row))
                    .collect()
            })?;
            expect!(
                listed
                    .iter()
                    .any(|(title, said)| title == "Rollout" && said.contains(&c[0])),
                "the search finds {listed:?}"
            );
            Ok(())
        },
    );

    // A sent message's text, as it is drawn and as find in thread finds it.
    steps.step(
        "both paths keep their literal tildes in the message and in thread search",
        |world, _, _| {
            const PATHS: &str = "compare ~/one with ~/two";
            let sent = |w: &World| {
                w.mc.commands
                    .iter()
                    .rfind(|command| command["type"] == json!("message.dispatch"))
                    .map(|command| text(&command["text"]))
            };
            world.wait_for("the message to be sent", move |w| sent(w).is_some())?;
            let sent = sent(world);
            expect!(
                sent.as_deref() == Some(PATHS),
                "the MC was sent {sent:?} as the message"
            );
            // The MC puts what it was sent in the thread.
            add_item(
                world,
                "user_message",
                json!({"text": sent.unwrap_or_default()}),
            )?;
            world.sync()?;
            let brick = window(world)?;
            world.wait_for_with(
                |w| drawn(w, brick, PATHS).is_ok(),
                |w| {
                    format!(
                        "the message to read {PATHS}: {}",
                        drawn(w, brick, PATHS).err().map_or(String::new(), |f| f.0)
                    )
                },
            )?;
            find(world, "~/one with ~/two")?;
            wait_count(world, brick, "1/1")?;
            world.wait_for_with(
                |w| selected_over(w, brick, "~/one with ~/two").is_ok(),
                |w| {
                    let why = selected_over(w, brick, "~/one with ~/two").err();
                    format!(
                        "the paths to be marked: {}",
                        why.map_or(String::new(), |f| f.0)
                    )
                },
            )?;
            let asked = world.mc.part::<FakeFinds>().asked.last().cloned();
            expect!(
                asked
                    .as_ref()
                    .is_some_and(|(_, ask)| ask["query"] == json!("~/one with ~/two")),
                "the MC was asked to find {asked:?}"
            );
            Ok(())
        },
    );
}
