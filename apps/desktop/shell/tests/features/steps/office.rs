//! The Office page (features/plugins/office.feature): its real package from
//! plugins/office, shown in the app's window against a fake of its MC part
//! that publishes the `office` topic as the MC part does (plugins/office/mc).
//! Who works on what is the MC's scenarios'
//! (apps/server-ex/test/steps/plugins/office_steps.exs); these say what the
//! page makes of it.
//!
//! The office's clock is held still (`inSight`) and moved by the steps, a
//! tick at a time, so nothing here waits for people to walk. What is painted
//! still takes frames, which `World::advance` draws.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use hal_c2_shell::project::identity::tint;
use ljos::item::KeyEvent;
use ljos::prelude::{ObjectId, Value};
use serde_json::{Map, Value as Json, json};

use super::files_identity::add_favicon;
use super::mc_plugin::{
    FakePluginPart, add_thread, change, entry_of, fake_plugin_part, manifest, package,
    publish_topic, run_fake_plugin, run_fake_plugin_on, shown_named, switch_to_tab,
};
use super::plugin::{click_item, shell};
use crate::brick::key_event;
use crate::fake_mc::Download;
use crate::harness::{Outcome, Q, Steps, at, show, text};
use crate::world::World;
use crate::{expect, fail};

const ID: &str = "office";
/// The machine a scenario picks beside the client's own.
const PEER: &str = "lab";

/// The office a scenario describes, and the page once it is open.
#[derive(Default)]
struct Office {
    page: Option<ObjectId>,
    /// What the MC part publishes: its people.
    people: Vec<Json>,
    published: bool,
    /// What the checks remember of the page between steps, a JS object.
    kept: Option<Value>,
}

/// What every check can use. `kept.before` is the office as the last change
/// found it, `kept.first` as the first one did.
const PRELUDE: &str = r##"
    const game = page.game, people = page.people, before = kept.before, first = kept.first;
    const want = (ok, wrong) => { if (!ok) throw new Error(wrong); };
    const same = (is, wanted, what) => want(JSON.stringify(is) === JSON.stringify(wanted), what + " is " + JSON.stringify(is) + ", not " + JSON.stringify(wanted));
    const actor = id => game.actors[id];
    const seat = id => page.world.seatOf[id];
    const pods = () => page.world.pods;
    const corner = () => pods().findIndex(pod => pod.review);
    const inCorner = id => !!seat(id) && seat(id).pod === corner();
    const onFloor = id => !!seat(id) && seat(id).pod !== corner();
    const apart = (a, b) => Math.abs(pods()[a].x - pods()[b].x) + Math.abs(pods()[a].y - pods()[b].y);
    const besideCorner = () => Math.min(...pods().map((_, i) => i).filter(i => i !== corner()).map(i => apart(i, corner())));
    const reviewers = people.filter(p => p.kind === "reviewer").map(p => p.id);
    const others = people.filter(p => p.kind !== "reviewer").map(p => p.id);
    const newcomers = people.map(p => p.id).filter(id => before && !(id in before.seats));
    const arrived = a => !!a?.goal && a.tx === a.goal.x && a.ty === a.goal.y && a.next < 0 && a.path.length === 0;
    const atDesk = id => arrived(actor(id)) && actor(id).goal.kind === "desk" && actor(id).tx === seat(id).x && actor(id).ty === seat(id).y;
    const runUntil = (done, limit, what) => {
        for (let i = 0; i < limit; i++) {
            if (done()) return;
            game.advance(1);
        }
        want(done(), what);
    };
    const keep = (ids, was) => {
        want(ids.length > 0, "nobody was there before");
        for (const id of ids)
            same(seat(id)?.index, (was ?? before).seats[id], id + "'s desk");
    };
    const stayers = () => people.map(p => p.id).filter(id => id in before.seats);
    const viewsIn = repeater => {
        const byKey = {};
        for (let i = 0; i < repeater.count; i++) {
            const item = repeater.itemAt(i);
            if (item) byKey[item.modelData.key] = item;
        }
        return byKey;
    };
    const markOf = id => viewsIn(page.markViews)["mark:" + seat(id).index];
    const find = (name, under) => {
        const item = under ?? page;
        if (item.objectName === name) return item;
        for (let i = 0; i < (item.children?.length ?? 0); i++) {
            const found = find(name, item.children[i]);
            if (found) return found;
        }
        return null;
    };
    const message = () => find("officeMessage").visible ? find("officeMessage").text : "";
    const rgb = color => [1, 3, 5].map(i => parseInt(color.slice(i, i + 2), 16));
    // How many pixels of `canvas` are `color`.
    const pixels = (canvas, color, x, y, w, h) => {
        const data = canvas.getContext("2d").getImageData(x, y, w, h).data, [r, g, b] = rgb(color);
        let n = 0;
        for (let i = 0; i < data.length; i += 4)
            if (data[i] === r && data[i + 1] === g && data[i + 2] === b && data[i + 3] === 255) n++;
        return n;
    };
    // The tile of letters on `id`'s desk, painted in its colour.
    const shows = (id, label, tint) => {
        const mark = markOf(id);
        want(mark.visible, id + "'s desk shows no project");
        same([mark.kind, mark.label, mark.tint], ["tile", label, tint], id + "'s mark");
        want(pixels(mark.children[0], tint, 0, 0, 9, 7) >= 7, "the letters are not painted in " + tint);
    };
    const fitOf = (cols, rows) => Math.min((game.width - 8) / (cols * 16), (game.height - 8) / (rows * 16));
    const isGrid = (across, down) => same([page.world.across, pods().length, page.world.seats.length, game.columns, game.rows], [across, across * down, across * down * 8, 6 * across + 15, 6 * down + 7], "the office (pods across, pods, desks, columns, rows)");
"##;

/// Fails with what `body`, JS that ends quietly when all is well, says is
/// wrong with the page.
fn check(world: &mut World, body: &str) -> Outcome {
    let engine = world.engine().clone();
    if world.part::<Office>().kept.is_none() {
        let kept = match engine.eval_js("({})") {
            Ok(kept) => kept,
            Err(error) => fail!("the checks' memory: {error}"),
        };
        world.part::<Office>().kept = Some(kept);
    }
    let office = world.part::<Office>();
    let (Some(page), Some(kept)) = (office.page, office.kept.clone()) else {
        fail!("the office page is not open");
    };
    let source = format!(
        "(function (page, kept) {{ try {{ {PRELUDE}\n{body}\n }} catch (e) {{ return String(e.message ?? e) + (e.lineNumber ? \" (line \" + e.lineNumber + \")\" : \"\"); }} return \"\"; }})"
    );
    let function = match engine.eval_js(&source) {
        Ok(function) => function,
        Err(error) => fail!("a check does not parse: {error}"),
    };
    let wrong = match engine.try_call_value(page, &function, &[Value::Object(page), kept]) {
        Ok(wrong) => engine.to_js_string(&wrong).to_string(),
        Err(error) => fail!("a check failed: {error:?}"),
    };
    expect!(wrong.is_empty(), "{wrong}");
    world.pump()
}

fn person(
    id: &str,
    title: &str,
    state: &str,
    activity: Option<&str>,
    parent: Option<&str>,
) -> Json {
    json!({
        "id": id, "title": title, "projectId": "p-api", "project": "api", "parentId": parent,
        "provider": "claudeAgent", "model": "claude-opus-5-5", "state": state, "activity": activity,
        "question": (state == "asking").then(|| json!({"kind": "approval", "since": "2026-11-18T21:00:00Z"})),
        "since": "2026-11-18T21:00:00Z",
    })
}

fn working(id: &str, parent: Option<&str>) -> Json {
    person(id, id, "working", Some("typing"), parent)
}

fn reviewer(id: &str, parent: Option<&str>) -> Json {
    let mut person = working(id, parent);
    person["kind"] = json!("reviewer");
    person
}

fn many(n: usize, prefix: &str, parent: Option<&str>) -> Vec<Json> {
    (0..n)
        .map(|i| working(&format!("{prefix}{i}"), parent))
        .collect()
}

fn reviewers(n: usize) -> Vec<Json> {
    (0..n).map(|i| reviewer(&format!("r{i}"), None)).collect()
}

/// A thread and its `n - 1` workers.
fn team(id: &str, n: usize) -> Vec<Json> {
    let mut team = vec![working(id, None)];
    team.extend(many(n - 1, &format!("{id}w"), Some(id)));
    team
}

fn in_project(mut person: Json, project: &str) -> Json {
    person["projectId"] = json!(project);
    person["project"] = json!(project);
    person
}

fn joined(lists: impl IntoIterator<Item = Vec<Json>>) -> Vec<Json> {
    lists.into_iter().flatten().collect()
}

fn count(captured: &str) -> Outcome<usize> {
    match captured.parse() {
        Ok(n) => Ok(n),
        Err(_) => fail!("{captured} is no number"),
    }
}

fn entry() -> Outcome<Json> {
    let read = manifest(&package(ID))?;
    let mut settings = Map::new();
    for setting in read["contributes"]["settings"]
        .as_array()
        .into_iter()
        .flatten()
    {
        settings.insert(text(&setting["key"]), setting["default"].clone());
    }
    Ok(entry_of(ID, &read, &Json::Object(settings)))
}

/// Opens the page's tab and holds the office's clock still.
fn open_page(world: &mut World) -> Outcome {
    if world.part::<Office>().page.is_some() {
        return Ok(());
    }
    switch_to_tab(world, "Office")?;
    let mut item = shown_named(world, "officeSummary")?;
    let brick = shell(world)?;
    while !matches!(
        brick.read(world, item, "floorPaints"),
        Value::Int(_) | Value::Real(_)
    ) {
        match brick.read(world, item, "parent") {
            Value::Object(parent) => item = parent,
            _ => fail!("the office's summary is in no office page"),
        }
    }
    brick.write(world, item, "inSight", Value::Bool(false))?;
    world.part::<Office>().page = Some(item);
    Ok(())
}

/// Publishes the scenario's office as the MC part would, and returns once the
/// page has it. Not by World::sync, whose round trip draws frames after it: the
/// office is seen as it arrives, before anyone in it is painted.
fn publish(world: &mut World) -> Outcome {
    let office = world.part::<Office>();
    office.published = true;
    let Some(page) = office.page else {
        fail!("the office page is not open");
    };
    let people = Json::Array(office.people.clone());
    fake_plugin_part(&mut world.mc, ID)?
        .topics
        .insert("office".into(), json!({"people": people, "talks": []}));
    publish_topic(&mut world.mc, ID, "office")?;
    let brick = shell(world)?;
    let shown = move |w: &World| {
        hal_c2_shell::json::from_value(w.engine(), &brick.read(w, page, "office"))["people"].clone()
    };
    world.wait_for_with(
        |w| shown(w) == people,
        |w| format!("the office to arrive; the page has {}", show(&shown(w))),
    )
}

/// The page is open and shows the office the scenario described.
fn ready(world: &mut World) -> Outcome {
    open_page(world)?;
    if world.part::<Office>().published {
        return Ok(());
    }
    publish(world)
}

/// Draws frames until the office and everyone in it are painted.
fn settled(world: &mut World) -> Outcome {
    ready(world)?;
    let brick = shell(world)?;
    let Some(page) = world.part::<Office>().page else {
        fail!("the office page is not open");
    };
    let game = shown_named(world, "officeScroller")?;
    for _ in 0..400 {
        if brick.flag(world, page, "settled")
            && brick.read(world, game, "sheetsPending").to_number() == 0.0
        {
            // The floor and marks asked for with the last sheet.
            world.advance(16)?;
            return world.advance(16);
        }
        world.advance(16)?;
    }
    fail!("the office is never drawn")
}

/// Remembers the office as it is now, for what a later step compares.
fn remember(world: &mut World) -> Outcome {
    settled(world)?;
    check(
        world,
        r#"
        const seats = {}, at = {};
        for (const p of people) {
            if (seat(p.id)) seats[p.id] = seat(p.id).index;
            at[p.id] = [actor(p.id).tx, actor(p.id).ty, actor(p.id).px, actor(p.id).py];
        }
        kept.before = {
            seats: seats, at: at, world: page.world, across: page.world.across, pods: pods().length,
            rows: game.rows, paints: page.floorPaints, marks: page.markPaints
        };
        kept.first = kept.first ?? kept.before;
        "#,
    )
}

/// The office changes to `edit` of the people in it.
fn becomes(world: &mut World, edit: impl FnOnce(&mut Vec<Json>)) -> Outcome {
    remember(world)?;
    edit(&mut world.part::<Office>().people);
    publish(world)
}

fn given(world: &mut World, people: Vec<Json>) -> Outcome {
    let office = world.part::<Office>();
    office.people = people;
    office.published = false;
    Ok(())
}

/// Resizes the window until the page in it is `width` by `height`. A phone's
/// window that becomes a tablet's lays itself out anew, with a new page in it:
/// that one is opened, unless the scenario's office is in the page already.
fn page_size(world: &mut World, width: f64, height: f64) -> Outcome {
    open_page(world)?;
    let brick = shell(world)?;
    let mut window = brick.size(world);
    let mut size = (Value::Null, Value::Null);
    let mut fits = false;
    for _ in 0..8 {
        let Some(page) = world.part::<Office>().page else {
            fail!("the office page is not open");
        };
        size = (
            brick.read(world, page, "width"),
            brick.read(world, page, "height"),
        );
        let number = |value: &Value| matches!(value, Value::Int(_) | Value::Real(_));
        if !number(&size.0) || !number(&size.1) {
            let office = world.part::<Office>();
            expect!(
                !office.published,
                "the window's new layout has another office page"
            );
            office.page = None;
            open_page(world)?;
            fits = false;
            continue;
        }
        let short = (width - size.0.to_number(), height - size.1.to_number());
        if short == (0.0, 0.0) {
            if fits {
                return Ok(());
            }
            // The office fits itself to the view once the resize is done, as
            // the phone picks its layout.
            fits = true;
            world.advance(1)?;
            continue;
        }
        fits = false;
        window = (window.0 + short.0, window.1 + short.1);
        world.resize(window.0, window.1)?;
        // A brick is sized by its host, not by the window: both at once, so
        // the office never sees a size in between.
        if let Some(root) = brick.root(world) {
            for (name, now) in [("width", window.0), ("height", window.1)] {
                if brick.read(world, root, name).to_number() != now
                    && let Err(error) = world.engine().write_by_name(root, name, Value::from(now))
                {
                    fail!("the page's window has no {name}: {error:?}");
                }
            }
            world.pump()?;
        }
    }
    fail!("the page is {size:?} in a window of {window:?}")
}

fn named_in_page(world: &mut World, name: &str) -> Outcome<ObjectId> {
    shown_named(world, name)
}

/// The project `id` in the sidebar, with the icon `picked` for it.
fn add_project(world: &mut World, id: &str, picked: Option<Json>) -> Outcome {
    let mut row = json!({
        "id": id, "title": id, "workspaceRoot": format!("/work/{id}"), "scripts": [],
        "createdAt": "2026-09-01T09:00:00Z", "updatedAt": "2026-09-01T09:00:00Z",
    });
    if let Some(picked) = &picked {
        row["projectIcon"] = picked.clone();
    }
    shell(world)?;
    world.mc.projects.insert(id.to_owned(), row.clone());
    world.mc.send_row_of(id, &row, "project");
    let key = format!("{}:{id}", world.mc.environment_id);
    let label = picked
        .map(|icon| text(&icon["monogramText"]))
        .unwrap_or_default();
    world.wait_for_with(
        |w| {
            let icon = w.state("projectIcons")[&key].clone();
            !icon.is_null() && (label.is_empty() || icon["text"] == json!(label))
        },
        |w| {
            format!(
                "the sidebar to have {key}'s icon, in {}",
                show(&w.state("projectIcons"))
            )
        },
    )?;
    world.sync()
}

fn monogram(label: &str, color: &str) -> Json {
    json!({"kind": "lucide", "name": "folder-code", "color": color, "monogramText": label})
}

/// The user picks `environment` in the page's list of machines.
fn pick_machine(world: &mut World, environment: &str) -> Outcome {
    let brick = shell(world)?;
    let summary = named_in_page(world, "officeSummary")?;
    let engine = world.engine().clone();
    let find = match engine.eval_js(
        "(function (summary) { const row = summary.parent.children; for (let i = 0; i < row.length; i++) if (row[i].visible && row[i].popup) return row[i]; return null; })",
    ) {
        Ok(find) => find,
        Err(error) => fail!("the list of machines: {error}"),
    };
    let combo = match engine.try_call_value(summary, &find, &[Value::Object(summary)]) {
        Ok(Value::Object(combo)) => combo,
        other => fail!("the page lists no machines: {other:?}"),
    };
    let Value::Object(popup) = brick.read(world, combo, "popup") else {
        fail!("the list of machines cannot open");
    };
    let offered = hal_c2_shell::json::from_value(&engine, &brick.read(world, combo, "model"));
    let labels = world.state("mcPlugins")["environments"].clone();
    let label = labels
        .as_array()
        .into_iter()
        .flatten()
        .find(|each| each["id"] == json!(environment))
        .map_or(environment.to_owned(), |each| text(&each["label"]));
    let Some(index) = offered
        .as_array()
        .and_then(|list| list.iter().position(|each| text(each) == label))
    else {
        fail!("the page offers {} and not {label}", show(&offered));
    };
    click_item(world, combo)?;
    world.wait_for_with(
        |w| brick.flag(w, popup, "opened"),
        |_| "the machines to open".into(),
    )?;
    let highlighted = |w: &World| brick.read(w, combo, "highlightedIndex").to_number();
    for _ in 0..4 {
        let on = highlighted(world);
        if on == index as f64 {
            break;
        }
        brick.press(world, if on < index as f64 { "down" } else { "up" })?;
    }
    expect!(
        highlighted(world) == index as f64,
        "{label} cannot be reached"
    );
    // A ComboBox picks on the key's release.
    let event = key_event("return")?;
    world.key(&event)?;
    world.key(&KeyEvent::release(event.key).with_modifiers(event.modifiers))?;
    world.sync()
}

pub fn register(steps: &mut Steps) {
    steps.step("an MC running the office plugin", |world, _, _| {
        let part = FakePluginPart {
            package: package(ID),
            ..Default::default()
        };
        run_fake_plugin(world, entry()?, part)
    });
    register_people(steps);
    register_size(steps);
    register_setting_up(steps);
    register_seats(steps);
    register_reviewers(steps);
    register_projects(steps);
}

fn register_people(steps: &mut Steps) {
    steps.step(r"the office has (\d+) threads", |world, c, _| {
        given(world, many(count(&c[0])?, "t", None))
    });
    steps.step(
        "the page draws 12 people with different looks: skin, hair, clothes and accessories",
        |world, _, _| {
            settled(world)?;
            check(
                world,
                r#"
                const looks = people.map(p => actor(p.id).look);
                same(new Set(looks.map(l => JSON.stringify(l))).size, 12, "how many looks there are");
                for (const [what, of] of [["skin", l => l.skin], ["hair", l => l.hair + l.style], ["clothes", l => l.top + l.shirt + l.pants], ["accessories", l => [l.glasses, l.headphones, l.hat, l.earrings, l.bow, l.lanyard].join()]])
                    want(new Set(looks.map(of)).size > 1, "everyone has the same " + what);
                for (const p of people)
                    want(find("officePerson:" + p.id)?.visible, p.id + " is not drawn");
                kept.looks = {};
                for (const p of people) kept.looks[p.id] = JSON.stringify(actor(p.id).look);
                "#,
            )
        },
    );
    steps.step("they are a mix of women and men", |world, _, _| {
        check(
            world,
            r#"
            const genders = people.map(p => actor(p.id).look.gender);
            for (const gender of ["woman", "man"]) want(genders.includes(gender), "no " + gender + " among " + genders);
            "#,
        )
    });
    steps.step("a thread drawn again after the page reopens looks as it did", |world, _, _| {
        // The plugin's page is made anew at its next revision, and nobody
        // comes in where they did before.
        let old = world.part::<Office>().page.take();
        change(world, ID, |entry| entry["revision"] = json!("2"))?;
        world.sync()?;
        let mut people = world.part::<Office>().people.clone();
        people.reverse();
        given(world, people)?;
        ready(world)?;
        expect!(world.part::<Office>().page != old, "the page did not reopen");
        check(
            world,
            "for (const p of people) same(JSON.stringify(actor(p.id).look), kept.looks[p.id], p.id + \"'s look\");",
        )
    });
    steps.step(
        r"the office has a thread with (\d+) workers",
        |world, c, _| {
            // Ids whose looks have both pets among them, as chance has it.
            let mut people = vec![working("lead", None)];
            people.extend(many(count(&c[0])?, "w", Some("lead")));
            given(world, people)
        },
    );
    steps.step("some of its workers are drawn as cats and some as dogs", |world, _, _| {
        settled(world)?;
        check(
            world,
            r#"
            const species = people.filter(p => p.parentId).map(p => actor(p.id).look.species);
            for (const pet of ["cat", "dog"]) want(species.includes(pet), "no " + pet + " among " + species);
            "#,
        )
    });
    steps.step("every thread that is not a worker is drawn as a person", |world, _, _| {
        check(
            world,
            r#"
            const leads = people.filter(p => !p.parentId);
            want(leads.length > 0, "every thread is a worker");
            for (const p of leads) same([actor(p.id).look.species, actor(p.id).look.pet], ["human", false], p.id);
            "#,
        )
    });
    steps.step(
        &format!(r"the office has a thread {Q} with (\d+) workers"),
        |world, c, _| {
            // Six others first: seated in the order they come, the team would be
            // split between two groups of desks.
            given(
                world,
                joined([many(6, "t", None), team(&c[0], count(&c[1])? + 1)]),
            )
        },
    );
    steps.step(
        &format!("each worker's desk is in the same group of desks as the desk of {Q}"),
        |world, c, _| {
            ready(world)?;
            check(
                world,
                &format!(
                    r#"
                    const lead = {}, workers = people.filter(p => p.parentId === lead).map(p => p.id);
                    want(workers.length > 0, "nobody works for " + lead);
                    for (const id of workers) {{
                        same(seat(id).pod, seat(lead).pod, id + "'s group of desks");
                        want(pods()[seat(lead).pod].seats.includes(seat(id)), id + "'s desk is not in it");
                    }}
                    "#,
                    json!(c[0])
                ),
            )
        },
    );
    steps.step("the office has grown its break room", |world, _, _| {
        given(world, many(12, "t", None))?;
        // Enough of them that it grows down, and not only across.
        becomes(world, |people| *people = many(110, "t", None))?;
        settled(world)?;
        check(
            world,
            r#"want(game.rows > before.rows, "the break room is as deep as before");"#,
        )
    });
    steps.step(
        "the wall between the rooms is painted from the top wall down to the floor",
        |world, _, _| {
            check(
                world,
                r##"
                const x = page.world.xd * 16 + 8, floor = find("officeFloor").getContext("2d");
                for (let y = 0; y < 5 * 16; y++) {
                    // In a wall's own colours: the floor shows through a hole.
                    const colour = "#" + Array.from(floor.getImageData(x, y, 1, 1).data).slice(0, 3).map(v => v.toString(16).padStart(2, "0")).join("");
                    want(["#4a4038", "#5d544b", "#6c6258"].includes(colour), "the wall is " + colour + " at " + y);
                }
                "##,
            )
        },
    );
    steps.step("the office has a thread asking, at its desk", |world, _, _| {
        // A group of desks of them, some with their screens towards us.
        given(world, (0..8).map(|i| person(&format!("a{i}"), "Ask", "asking", None, None)).collect())?;
        settled(world)?;
        check(
            world,
            r#"runUntil(() => people.every(p => atDesk(p.id)), 1500, "they are not at their desks");"#,
        )
    });
    steps.step("its screen never shows a game, a video, a meme or shopping", |world, _, _| {
        check(
            world,
            r#"
            const screens = () => Object.values(viewsIn(page.screenViews)).filter(s => people.some(p => seat(p.id).index === s.modelData.seat));
            want(screens().some(s => s.visible), "no screen of theirs can be seen");
            for (let t = 0; t < 1500; t++) {
                game.advance(1);
                for (const s of screens()) same([s.slack, s.slacking], ["", false], "a screen");
            }
            "#,
        )
    });
    steps.step(
        &format!("the office has a thread {Q} asking"),
        |world, c, _| {
            given(
                world,
                vec![
                    person("one", &c[0], "asking", None, None),
                    working("busy", None),
                ],
            )
        },
    );
    steps.step(
        "its person stands at its desk with a question mark over its head",
        |world, _, _| {
            settled(world)?;
            check(
                world,
                r#"
                runUntil(() => atDesk("one"), 1500, "it is not at its desk");
                same([actor("one").goal.pose, actor("one").headIcon], ["ask", "ask"], "its pose and icon");
                want(find("officeIcon:one").visible, "no question mark shows");
                want(!find("officeIcon:busy").visible, "one shows over someone who asks nothing");
                "#,
            )
        },
    );
    steps.step("the user clicks that person", |world, _, _| {
        let title = text(&world.part::<Office>().people[0]["title"]);
        add_thread(world, "one", &title, None)?;
        let person = named_in_page(world, "officePerson:one")?;
        click_item(world, person)?;
        world.wait_for_with(
            |w| at(&w.state("route"), "title") == &json!(title),
            |w| format!("{title} to open; the route is {}", show(&w.state("route"))),
        )
    });
    steps.step(
        &format!("the office has a thread {Q} working, testing"),
        |world, c, _| {
            given(
                world,
                vec![person("one", &c[0], "working", Some("testing"), None)],
            )
        },
    );
    steps.step("the user hovers its person", |world, _, _| {
        settled(world)?;
        check(
            world,
            r#"runUntil(() => atDesk(people[0].id), 1500, "it is not at its desk");"#,
        )?;
        let id = text(&world.part::<Office>().people[0]["id"]);
        let person = named_in_page(world, &format!("officePerson:{id}"))?;
        let (x, y) = shell(world)?.at(world, person, 0.5, 0.5)?;
        world.hover_at(x, y)?;
        check(
            world,
            r#"want(find("officeCard").visible, "no card shows");"#,
        )
    });
    steps.step(
        &format!("a card names {Q}, its project, its agent and model, and that it is testing"),
        |world, c, _| {
            check(
                world,
                &format!(
                    r#"
                    const says = name => find(name).visible ? find(name).text : "";
                    same([says("officeCardTitle"), says("officeCardProject"), says("officeCardAgent")], [{}, "api", "claudeAgent · claude-opus-5-5"], "the card");
                    want(/test/i.test(says("officeCardState")), "it says " + says("officeCardState"));
                    "#,
                    json!(c[0])
                ),
            )
        },
    );
}

fn register_size(steps: &mut Steps) {
    steps.step(r"the page is (\d+) by (\d+)", |world, c, _| {
        if world.part::<Office>().published {
            remember(world)?;
        }
        page_size(world, count(&c[0])? as f64, count(&c[1])? as f64)
    });
    steps.step(
        "the office has 40 threads,? at its 40 desks outside the review corner",
        |world, _, _| {
            given(world, many(40, "t", None))?;
            ready(world)?;
            check(
                world,
                r#"
                same(page.world.seats.length, 48, "how many desks there are");
                for (const id of others) want(onFloor(id), id + " has no desk on the floor");
                "#,
            )
        },
    );
    steps.step(r"it has (\d+) threads", |world, c, _| {
        let people = many(count(&c[0])?, "t", None);
        becomes(world, |now| *now = people)
    });
    steps.step(r"then it has (\d+) threads", |world, c, _| {
        // Once the desks of those who came in before are in and drawn.
        check(
            world,
            r#"runUntil(() => page.moves === 0, 6000, "the newcomers' desks are never in");"#,
        )?;
        settled(world)?;
        check(
            world,
            r#"same(page.markPaints - before.marks, newcomers.length, "how many of the newcomers' marks were drawn");"#,
        )?;
        let people = many(count(&c[0])?, "t", None);
        becomes(world, |now| *now = people)
    });
    steps.step(
        "the office has two rows of four pods, 64 desks, as deep as before",
        |world, _, _| {
            check(
                world,
                r#"isGrid(4, 2); same(game.rows, before.rows, "how deep it is");"#,
            )
        },
    );
    steps.step("the 41st person has a desk in a new pod", |world, _, _| {
        check(
            world,
            r#"want(seat("t40")?.pod >= before.pods, "it sits at pod " + seat("t40")?.pod);"#,
        )
    });
    steps.step(
        "everyone else keeps (?:their desk|their desks)",
        |world, _, _| check(world, "keep(stayers());"),
    );
    steps.step("the office is drawn again once, for its new size", |world, _, _| {
        settled(world)?;
        check(
            world,
            r#"
            same(page.floorPaints - before.paints, 1, "how often it was drawn");
            const floor = find("officeFloor");
            same([floor.width, floor.height], [game.columns * 16, game.rows * 16], "the size it was drawn at");
            "#,
        )
    });
    steps.step(
        "its pods are in the grid that fits the page at the biggest scale",
        |world, _, _| {
            ready(world)?;
            check(
                world,
                r#"
                // Desks for all outside the review corner, in at least two rows.
                const needed = Math.ceil(people.length / 8) + 1;
                let best = 0;
                for (let across = 1; across <= needed; across++)
                    best = Math.max(best, fitOf(6 * across + 15, 6 * Math.max(2, Math.ceil(needed / across)) + 7));
                want(pods().length >= needed, "there are not enough desks");
                want(Math.abs(fitOf(game.columns, game.rows) - best) < 1e-6, "it fits at " + fitOf(game.columns, game.rows) + ", and could at " + best);
                "#,
            )
        },
    );
    steps.step("it shows bigger than in rows of three pods", |world, _, _| {
        check(
            world,
            r#"
            const rows = 6 * Math.ceil((Math.ceil(people.length / 8) + 1) / 3) + 7;
            want(game.fitScale > fitOf(33, rows), "it shows at " + game.fitScale + ", three to a row at " + fitOf(33, rows));
            "#,
        )
    });
    steps.step("the office has fewer pods to a row than before", |world, _, _| {
        check(
            world,
            r#"want(page.world.across < before.across, page.world.across + " to a row, and " + before.across + " before");"#,
        )
    });
    steps.step(
        "everyone keeps their desk and walks there from where they were",
        |world, _, _| {
            check(
                world,
                r#"
                keep(people.map(p => p.id));
                for (const { id } of people) {
                    const [x, y] = before.at[id], a = actor(id);
                    // Those where the break room now is step out of it.
                    if (x < page.world.xd && y < page.world.rows)
                        want(Math.abs(a.tx - x) + Math.abs(a.ty - y) <= 2, id + " is not where it was");
                    else
                        want(a.tx < page.world.xd, id + " is in the break room");
                }
                want(people.some(p => !atDesk(p.id)), "nobody has to walk");
                for (const { id } of people)
                    runUntil(() => atDesk(id), 1500, id + " does not get to its desk");
                "#,
            )
        },
    );
    steps.step(
        "the office has two rows of three pods, 48 desks",
        |world, _, _| {
            ready(world)?;
            check(world, "isGrid(3, 2);")
        },
    );
    steps.step(
        r"the office has (\d+) threads and a reviewer",
        |world, c, _| {
            given(
                world,
                joined([many(count(&c[0])?, "t", None), reviewers(1)]),
            )
        },
    );
    steps.step("the office is one column of six pods", |world, _, _| {
        ready(world)?;
        check(
            world,
            r#"isGrid(1, 6); same(new Set(pods().map(p => p.x)).size, 1, "how many columns there are");"#,
        )
    });
    steps.step("the review corner is the top pod, where the reviewer sits", |world, _, _| {
        check(
            world,
            r#"
            same(pods()[corner()].y, Math.min(...pods().map(p => p.y)), "how far down the corner is");
            want(inCorner("r0"), "the reviewer sits elsewhere");
            "#,
        )
    });
    steps.step(
        r"the page is (\d+) by (\d+) and the office has (\d+) threads",
        |world, c, _| {
            page_size(world, count(&c[0])? as f64, count(&c[1])? as f64)?;
            given(world, many(count(&c[2])?, "t", None))?;
            settled(world)?;
            check(world, "game.advance(20);")
        },
    );
    steps.step(
        r"the page is (\d+) by (\d+) and then (\d+) by (\d+)",
        |world, c, _| {
            remember(world)?;
            page_size(world, count(&c[0])? as f64, count(&c[1])? as f64)?;
            page_size(world, count(&c[2])? as f64, count(&c[3])? as f64)
        },
    );
    steps.step("the office is not built or drawn again", |world, _, _| {
        settled(world)?;
        check(
            world,
            r#"
            want(page.world === before.world, "it was built again");
            same(page.floorPaints, before.paints, "how often it was drawn");
            "#,
        )
    });
    steps.step("nobody moves", |world, _, _| {
        check(
            world,
            r#"for (const { id } of people) same([actor(id).tx, actor(id).ty, actor(id).px, actor(id).py], before.at[id], "where " + id + " is");"#,
        )
    });
    steps.step("the office is empty", |world, _, _| {
        given(world, Vec::new())
    });
    steps.step("it is empty again before any desk is carried in", |world, _, _| {
        check(world, r#"want(pods().length > 6, "75 people fit in six pods"); same(page.deskCount, 0, "how many desks are in");"#)?;
        becomes(world, Vec::clear)
    });
    steps.step("the office is back to six pods straight away", |world, _, _| {
        check(world, r#"same(pods().length, 6, "how many pods there are"); same(page.closeTo, 0, "what it still closes to");"#)
    });
    steps.step(
        r"the office has (\d+) threads and (\d+) reviewers, in six pods",
        |world, c, _| {
            given(
                world,
                joined([many(count(&c[0])?, "t", None), reviewers(count(&c[1])?)]),
            )?;
            ready(world)?;
            check(
                world,
                r#"same(pods().length, 6, "how many pods there are");"#,
            )
        },
    );
    steps.step("a ninth reviewer comes in", |world, _, _| {
        becomes(world, |people| people.push(reviewer("r8", None)))
    });
    steps.step("the office has more pods", |world, _, _| {
        check(
            world,
            r#"want(pods().length > before.pods, "it still has " + pods().length); want(people.every(p => seat(p.id)), "someone has no desk");"#,
        )
    });
    steps.step(
        "one of them turns out to be a reviewer, delegated to by a new reviewer",
        |world, _, _| {
            becomes(world, |people| {
                people[39] = reviewer("t39", Some("lead"));
                people.push(reviewer("lead", None));
            })
        },
    );
    steps.step("then another thread comes in", |world, _, _| {
        check(
            world,
            r#"same(pods().length, 6, "how many pods there are");"#,
        )?;
        becomes(world, |people| people.push(working("t40", None)))
    });
    steps.step("the office grows, so everyone has a desk", |world, _, _| {
        check(
            world,
            r#"
            want(pods().length > before.pods, "it still has " + pods().length + " pods");
            for (const { id } of people) want(seat(id), id + " has no desk");
            "#,
        )
    });
    steps.step(
        "the office shrinks back to two rows of three pods, 48 desks",
        |world, _, _| {
            check(
                world,
                r#"
                want(before.pods > 6, "it had not grown");
                runUntil(() => pods().length === 6, 6000, "it still has " + pods().length + " pods");
                isGrid(3, 2);
                "#,
            )
        },
    );
    steps.step("nothing in the office is drawn again", |world, _, _| {
        check(world, "game.advance(1500);")?;
        settled(world)?;
        check(
            world,
            r#"
            want(page.world === first.world, "the office was built again");
            same(page.floorPaints, first.paints, "how often it was drawn");
            // Only the marks of the eight desks that came in, once each.
            same(page.markPaints - first.marks, 8, "how many marks were drawn");
            "#,
        )
    });
}

fn register_setting_up(steps: &mut Steps) {
    steps.step(
        r"the office has (\d+) threads working, typing",
        |world, c, _| given(world, many(count(&c[0])?, "t", None)),
    );
    steps.step("the office page opens", |world, _, _| ready(world));
    steps.step(
        "each person sits at a desk that is already there",
        |world, _, _| {
            check(
                world,
                r#"
            same([page.deskCount, page.moves], [people.length, 0], "desks in and being carried");
            for (const { id } of people) want(atDesk(id), id + " is not at its desk");
            "#,
            )
        },
    );
    steps.step(
        &format!("its header is laid out and the office says {Q}"),
        |world, c, _| {
            check(
                world,
                &format!(
                    r#"
                    same(message(), {}, "what it says");
                    same(find("officeStage").opacity, 0, "how much of the half-drawn office shows");
                    want(!find("officePerson:t0").visible, "someone in it can be clicked");
                    const summary = find("officeSummary"), zoom = find("officeZoomIn");
                    want(summary.width > 0 && zoom.x >= summary.x + summary.width, "the zoom buttons are over the summary");
                    "#,
                    json!(c[0])
                ),
            )
        },
    );
    steps.step(
        "the page keeps drawing frames while the people are drawn a few at a time",
        |world, _, _| {
            let game = named_in_page(world, "officeScroller")?;
            let brick = shell(world)?;
            let pending = |w: &World| brick.read(w, game, "sheetsPending").to_number() as i64;
            let mut left = vec![pending(world)];
            // Up to the last few: `everyone is drawn` is the next step's.
            while left[left.len() - 1] > 10 {
                expect!(
                    left.len() < 400,
                    "the people are never drawn: {left:?} left"
                );
                // The next frame, a display's sixtieth of a second later.
                world.advance(16)?;
                left.push(pending(world));
            }
            expect!(
                left[0] > 20 && left.windows(2).all(|frames| frames[0] - frames[1] <= 10),
                "from frame to frame {left:?} people were left to draw"
            );
            Ok(())
        },
    );
    steps.step("everyone is drawn", |world, _, _| settled(world));
    steps.step(
        "the office shows with each person at a desk, and the message is gone",
        |world, _, _| {
            check(
                world,
                r#"
                same([message(), find("officeStage").opacity], ["", 1], "the message and how much shows");
                for (const { id } of people) want(atDesk(id) && find("officePerson:" + id).visible, id + " is not at its desk");
                "#,
            )
        },
    );
    steps.step("it has another thread", |world, _, _| {
        becomes(world, |people| people.push(working("another", None)))
    });
    steps.step("the office does not say it is being set up again", |world, _, _| {
        check(
            world,
            r#"want(game.sheetsPending > 0, "the newcomer is drawn already"); same(message(), "", "what it says");"#,
        )?;
        settled(world)?;
        check(world, r#"same(message(), "", "what it says");"#)
    });
    steps.step(
        "the office page is open on a machine whose office has not arrived",
        |world, _, _| open_page(world),
    );
    steps.step(&format!("the office says {Q}"), |world, c, _| {
        check(
            world,
            &format!(r#"same(message(), {}, "what it says");"#, json!(c[0])),
        )
    });
    steps.step("its office arrives with no threads", |world, _, _| {
        given(world, Vec::new())?;
        ready(world)
    });

    // Another machine's office.
    steps.step(
        r"the office page is open and set up on a machine with (\d+) threads",
        |world, c, _| {
            run_fake_plugin_on(world, PEER, entry()?)?;
            given(world, many(count(&c[0])?, "t", None))?;
            settled(world)
        },
    );
    steps.step(
        r"the user picks another machine with (\d+) threads",
        |world, c, _| {
            let value = json!({"people": many(count(&c[0])?, "x", None), "talks": []});
            fake_plugin_part(&mut world.mc, ID)?
                .topics_on
                .insert(PEER.into(), [("office".to_owned(), value)].into());
            publish_topic(&mut world.mc, ID, "office")?;
            world.sync()?;
            pick_machine(world, PEER)
        },
    );
    steps.step(r"the office says it is being set up until those (\d+) are drawn", |world, c, _| {
        check(
            world,
            &format!(
                r#"
                same([message(), page.settled], ["Setting up the office…", false], "what it says");
                same(Object.keys(game.actors).sort(), [...Array({}).keys()].map(i => "x" + i), "who is in");
                "#,
                c[0].as_str()
            ),
        )?;
        let game = named_in_page(world, "officeScroller")?;
        let brick = shell(world)?;
        for _ in 0..400 {
            let left = brick.read(world, game, "sheetsPending").to_number();
            if left == 0.0 {
                break;
            }
            check(world, r#"same(message(), "Setting up the office…", "what it says while they are drawn");"#)?;
            world.advance(16)?;
        }
        settled(world)?;
        check(world, r#"same(message(), "", "what it says once they are");"#)
    });
    steps.step("the user picks the first machine again", |world, _, _| {
        let environment = world.mc.environment_id.clone();
        pick_machine(world, &environment)
    });
    steps.step(
        r"the office says it is being set up, and its (\d+) people are at their desks, not walking in",
        |world, c, _| {
            check(
                world,
                &format!(
                    r#"
                    same(message(), "Setting up the office…", "what it says");
                    same(people.length, {}, "how many are in");
                    for (const {{ id }} of people) want(atDesk(id) && !page.outside.includes(id), id + " is not at its desk");
                    "#,
                    c[0].as_str()
                ),
            )
        },
    );
}

fn register_seats(steps: &mut Steps) {
    steps.step(
        &format!(
            "the office has a thread {Q} with a worker and a thread {Q} with 2 workers, sharing a group of desks"
        ),
        |world, c, _| {
            given(world, joined([team(&c[0], 2), team(&c[1], 3)]))?;
            ready(world)?;
            check(world, r#"same(new Set(people.map(p => seat(p.id).pod)).size, 1, "how many groups of desks they have");"#)
        },
    );
    steps.step(
        &format!("{Q} delegates to another worker"),
        |world, c, _| {
            let worker = working("newcomer", Some(&c[0]));
            becomes(world, |people| people.insert(2, worker))
        },
    );
    steps.step(
        &format!("the new worker sits with {Q} and everyone else stays at their desk"),
        |world, c, _| {
            check(
                world,
                &format!(
                    r#"
                    keep(stayers());
                    same(seat("newcomer").pod, seat({}).pod, "its group of desks");
                    runUntil(() => page.moves === 0 && atDesk("newcomer"), 3000, "it does not get to its desk");
                    for (const id of stayers()) want(atDesk(id), id + " left its desk");
                    "#,
                    json!(c[0])
                ),
            )
        },
    );
    steps.step(&format!("the first worker of {Q} leaves"), |world, c, _| {
        let gone = format!("{}w0", c[0].as_str());
        becomes(world, |people| people.retain(|p| p["id"] != json!(gone)))
    });
    steps.step(
        "only its desk is carried out and everyone else stays at their desk",
        |world, _, _| {
            check(
                world,
                r#"
                const gone = Object.keys(before.seats).filter(id => !people.some(p => p.id === id));
                same(gone.length, 1, "how many left");
                const desk = page.world.seats[before.seats[gone[0]]];
                same(page.jobs, [desk.index], "the desks to carry");
                keep(people.map(p => p.id));
                runUntil(() => page.moves === 0, 3000, "its desk is never out");
                same(desk.state, "out", "its desk");
                keep(people.map(p => p.id));
                for (const { id } of people) want(atDesk(id), id + " left its desk");
                "#,
            )
        },
    );
    steps.step(
        "a team has outgrown its group of desks and gains another worker",
        |world, _, _| {
            // Five teams fill the floor; then a pod by the last team's and
            // one far from it empty.
            becomes(world, |people| *people = Vec::new())?;
            becomes(world, |people| {
                *people = joined(["x", "y", "z", "u", "a"].map(|id| team(id, 8)));
            })?;
            becomes(world, |people| {
                *people = joined(["y", "z"].map(|id| team(id, 8)));
                people.extend(team("a", 9));
            })
        },
    );
    steps.step(
        "the team stays where it is and only the new worker sits at the nearest free desk",
        |world, _, _| {
            check(
                world,
                r#"
                same(newcomers, ["aw7"], "who came in");
                keep(stayers());
                const home = seat("a").pod;
                same(new Set(stayers().filter(id => id[0] === "a").map(id => seat(id).pod)).size, 1, "how many groups of desks the team had");
                const free = pods().map((pod, i) => i).filter(i => i !== corner() && !pods()[i].seats.some(s => stayers().some(id => seat(id) === s)));
                want(free.length > 1, "it has no choice of desks");
                same(apart(seat("aw7").pod, home), Math.min(...free.map(i => apart(i, home))), "how far off it sits");
                "#,
            )
        },
    );
}

fn register_reviewers(steps: &mut Steps) {
    steps.step(
        "the reviewer sits in the review corner, under its sign and by its whiteboard",
        |world, _, _| {
            settled(world)?;
            check(
                world,
                r##"
                want(inCorner("r0"), "it sits elsewhere");
                runUntil(() => atDesk("r0"), 1500, "it is not at its desk");
                const pod = pods()[corner()], left = pod.x * 16, right = left + 6 * 16;
                same(pod.y, Math.min(...pods().map(p => p.y)), "how far down the corner is");
                const board = page.world.boards.find(b => b.review);
                want(board && board.x + 38 > left && board.x < right, "its whiteboard is not over it");
                const x = (page.world.xd - 2) * 16 + 1;
                want(x + 30 > left && x < right, "the sign is not over it");
                const floor = find("officeFloor");
                want(pixels(floor, "#2f7a55", x, 14, 30, 11) > 100 && pixels(floor, "#f2efe8", x, 14, 30, 11) > 30, "the sign is not painted");
                "##,
            )
        },
    );
    steps.step(r"the (\d+) threads sit on the floor", |world, c, _| {
        check(
            world,
            &format!(
                r#"same(others.length, {}, "how many threads there are"); for (const id of others) want(onFloor(id), id + " has no desk on the floor");"#,
                c[0].as_str()
            ),
        )
    });
    steps.step(
        r"the office has a reviewer and (\d+) workers it delegated to",
        |world, c, _| {
            // The MC part makes a reviewer's workers reviewers too.
            let n = count(&c[0])?;
            let mut people = vec![reviewer("r", None)];
            people.extend((0..n).map(|i| reviewer(&format!("w{i}"), Some("r"))));
            given(world, people)
        },
    );
    steps.step(
        "the workers sit in the review corner with it",
        |world, _, _| {
            ready(world)?;
            check(
                world,
                r#"for (const { id } of people) want(inCorner(id), id + " sits elsewhere");"#,
            )
        },
    );
    steps.step("it has a reviewer too", |world, _, _| {
        becomes(world, |people| people.push(reviewer("r", None)))
    });
    steps.step(
        "a mover carries a desk into the review corner and the reviewer sits down at it",
        |world, _, _| {
            check(
                world,
                r#"
                want(inCorner("r"), "its desk is elsewhere");
                same(page.jobs, [seat("r").index], "the desks to carry");
                let carried = false;
                runUntil(() => {
                    carried = carried || Object.values(page.crew.members).some(m => m.carrying && m.job === seat("r").index);
                    want(!atDesk("r") || seat("r").state === "in", "it sits where there is no desk");
                    return page.moves === 0 && atDesk("r");
                }, 3000, "it never sits at its desk");
                want(carried, "nobody carried it in");
                "#,
            )
        },
    );
    steps.step(r"the office has (\d+) reviewers", |world, c, _| {
        given(world, reviewers(count(&c[0])?))
    });
    steps.step(
        "8 of them sit in the review corner and the other 2 at the pod next to it",
        |world, _, _| {
            ready(world)?;
            check(
                world,
                r#"
                const spilt = reviewers.filter(id => !inCorner(id));
                same([reviewers.length, spilt.length], [10, 2], "reviewers, and those out of the corner");
                for (const id of spilt) same(apart(seat(id).pod, corner()), besideCorner(), "how far from the corner " + id + " sits");
                "#,
            )
        },
    );
    steps.step("a reviewer in the corner leaves", |world, _, _| {
        becomes(world, |people| people.retain(|p| p["id"] != json!("r0")))?;
        check(world, r#"same(page.world.pods[corner()].seats.some(s => s.index === before.seats["r0"]), true, "whether it was in the corner");"#)
    });
    steps.step("the others keep their desks", |world, _, _| {
        check(world, "keep(people.map(p => p.id));")
    });

    // A team of reviewers that did not fit in the corner. "The pod under it"
    // and "the pod beside it" are of an office three pods across.
    steps.step(
        "the review corner is full and a reviewer with a worker sits at the pod under it",
        |world, _, _| {
            page_size(world, 1200.0, 760.0)?;
            given(
                world,
                joined([team("x", 8), team("y", 8), reviewers(8), vec![reviewer("s", None), reviewer("sw0", Some("s"))]]),
            )?;
            ready(world)?;
            check(
                world,
                r#"
                for (const id of reviewers.slice(0, 8)) want(inCorner(id), id + " is not in the corner");
                const under = pods()[seat("s").pod], top = pods()[corner()];
                want(under.x === top.x && under.y === top.y + 6, "s sits at " + under.x + ", " + under.y);
                same(seat("sw0").pod, seat("s").pod, "its worker's pod");
                kept.home = seat("s").pod;
                kept.beside = seat("y").pod;
                same(apart(kept.beside, corner()), besideCorner(), "how far team y is from the corner");
                "#,
            )
        },
    );
    steps.step("the pod beside the corner empties", |world, _, _| {
        becomes(world, |people| {
            people.retain(|p| !text(&p["id"]).starts_with('y'))
        })
    });
    steps.step("the reviewer delegates to another worker", |world, _, _| {
        becomes(world, |people| people.push(reviewer("sw1", Some("s"))))
    });
    steps.step(
        "the new worker sits at the pod under the corner with its team",
        |world, _, _| check(world, r#"same(seat("sw1").pod, kept.home, "its pod");"#),
    );
    steps.step("the team grows past that pod's desks", |world, _, _| {
        becomes(world, |people| {
            people.extend((2..9).map(|i| reviewer(&format!("sw{i}"), Some("s"))));
        })
    });
    steps.step(
        "its newcomers who do not fit sit at the pod beside it, not the one beside the corner",
        |world, _, _| {
            check(
                world,
                r#"
                keep(stayers());
                const out = newcomers.filter(id => seat(id).pod !== kept.home);
                same([newcomers.length, out.length], [7, 2], "newcomers, and those who do not fit");
                for (const id of out) {
                    const pod = pods()[seat(id).pod], home = pods()[kept.home];
                    want(seat(id).pod !== kept.beside, id + " sits beside the corner");
                    want(pod.y === home.y && Math.abs(pod.x - home.x) === 6, id + " sits at " + pod.x + ", " + pod.y);
                }
                "#,
            )
        },
    );

    // Who turns out to be a reviewer, or one no more.
    steps.step(
        "the office has 2 threads and a worker on the floor whose lead is not in yet",
        |world, _, _| {
            given(
                world,
                joined([many(2, "t", None), vec![working("w", Some("r"))]]),
            )?;
            ready(world)?;
            check(world, r#"want(onFloor("w"), "it is not on the floor");"#)
        },
    );
    steps.step("the office has a worker planning whose lead is not in yet", |world, _, _| {
        // Wide enough for an ordinary whiteboard beside the review corner's.
        page_size(world, 1200.0, 760.0)?;
        given(world, vec![person("w", "Check tests", "working", Some("planning"), Some("r"))])?;
        ready(world)?;
        check(
            world,
            r#"same(page.world.boards.find(b => b.key === actor("w").goal.board)?.review ?? false, false, "whether it plans at the review whiteboard");"#,
        )
    });
    steps.step(
        "its lead comes in as a reviewer, making the worker one too",
        |world, _, _| {
            becomes(world, |people| {
                for person in people.iter_mut().filter(|p| p["id"] == json!("w")) {
                    person["kind"] = json!("reviewer");
                }
                people.push(reviewer("r", None));
            })
        },
    );
    steps.step(
        "the worker keeps its desk on the floor and the lead sits in the review corner",
        |world, _, _| {
            check(
                world,
                r#"keep(["w"]); want(onFloor("w"), "the worker is in the corner"); want(inCorner("r"), "the lead is not in the corner");"#,
            )
        },
    );
    steps.step("the lead delegates to another worker", |world, _, _| {
        check(
            world,
            r#"runUntil(() => page.moves === 0, 3000, "the lead's desk is never in");"#,
        )?;
        becomes(world, |people| people.push(reviewer("w2", Some("r"))))
    });
    steps.step(
        "the new worker sits in the review corner with the lead",
        |world, _, _| {
            check(
                world,
                r#"want(inCorner("w2") && inCorner("r"), "they do not sit there"); keep(stayers()); same(actor("w").goal?.kind, "desk", "where the first worker is");"#,
            )
        },
    );
    steps.step(
        "the worker plans at the review corner's whiteboard and keeps its desk",
        |world, _, _| {
            check(
                world,
                r#"
                same(page.world.boards.find(b => b.key === actor("w").goal.board)?.review, true, "whether it goes to the review whiteboard");
                keep(["w"]);
                runUntil(() => arrived(actor("w")), 1500, "it never gets there");
                same(actor("w").goal.pose, "board", "what it does there");
                "#,
            )
        },
    );
    steps.step(
        "the office has a thread with a worker and a reviewer it delegated to",
        |world, _, _| {
            given(
                world,
                joined([team("lead", 2), vec![reviewer("r", Some("lead"))]]),
            )
        },
    );
    steps.step("the reviewer sits in the review corner", |world, _, _| {
        ready(world)?;
        check(
            world,
            r#"same(reviewers.length, 1, "how many reviewers there are"); want(inCorner(reviewers[0]), "it sits elsewhere");"#,
        )
    });
    steps.step(
        "the thread and its other worker sit together on the floor",
        |world, _, _| {
            check(
                world,
                r#"want(onFloor("lead"), "the thread is not on the floor"); same(seat("leadw0").pod, seat("lead").pod, "the worker's pod");"#,
            )
        },
    );
    steps.step(
        "the review corner is full and a thread with a worker sits across the office from it",
        |world, _, _| {
            page_size(world, 1200.0, 760.0)?;
            given(world, joined([team("lead", 2), reviewers(8)]))?;
            ready(world)?;
            check(
                world,
                r#"
                for (const id of reviewers) want(inCorner(id), id + " is not in the corner");
                want(apart(seat("lead").pod, corner()) > besideCorner(), "the thread sits beside the corner");
                "#,
            )
        },
    );
    steps.step("the thread delegates to a reviewer", |world, _, _| {
        becomes(world, |people| {
            people.insert(2, reviewer("lr", Some("lead")))
        })
    });
    steps.step(
        "the reviewer sits at the pod next to the review corner, not by the thread",
        |world, _, _| {
            check(
                world,
                r#"
                same(apart(seat("lr").pod, corner()), besideCorner(), "how far from the corner it sits");
                want(!inCorner("lr") && seat("lr").pod !== seat("lead").pod, "it sits in the corner or by the thread");
                "#,
            )
        },
    );
    steps.step("none of (?:them|the threads) sits in the review corner", |world, _, _| {
        ready(world)?;
        check(world, r#"want(others.length > 0, "there are no threads"); for (const id of others) want(onFloor(id), id + " does");"#)
    });
    steps.step(r"it has (\d+) threads and a reviewer", |world, c, _| {
        let people = joined([many(count(&c[0])?, "t", None), reviewers(1)]);
        becomes(world, |now| *now = people)
    });
    steps.step("the office grows", |world, _, _| {
        check(
            world,
            r#"want(pods().length > before.pods, "it still has " + pods().length + " pods");"#,
        )
    });
    steps.step(
        "the office has 2 reviewers in the review corner",
        |world, _, _| {
            given(world, reviewers(2))?;
            ready(world)?;
            check(
                world,
                r#"want(reviewers.every(inCorner), "they sit elsewhere");"#,
            )
        },
    );
    steps.step(
        "(?:one of them|the reviewer) is a reviewer no more",
        |world, _, _| {
            becomes(world, |people| {
                for person in people.iter_mut().filter(|p| p["id"] == json!("r0")) {
                    if let Some(person) = person.as_object_mut() {
                        person.remove("kind");
                    }
                }
            })
        },
    );
    steps.step(
        "it sits on the floor and the other keeps its corner desk",
        |world, _, _| {
            check(
                world,
                r#"want(onFloor("r0"), "it is not on the floor"); keep(["r1"]); want(inCorner("r1"), "the other left the corner");"#,
            )
        },
    );
    steps.step(
        "the office has 10 reviewers and 8 teams of 5 threads, the reviewers listed first",
        |world, _, _| {
            let teams = joined((0..8).map(|i| team(&format!("l{i}"), 5)));
            given(world, joined([reviewers(10), teams]))
        },
    );
    steps.step("every thread in the teams has a desk on the floor", |world, _, _| {
        ready(world)?;
        check(
            world,
            r#"same(others.length, 40, "how many threads there are"); for (const id of others) want(onFloor(id), id + " has none");"#,
        )
    });
    steps.step(
        "8 of the reviewers sit in the review corner and the other 2 at desks on the floor",
        |world, _, _| {
            check(
                world,
                r#"same([reviewers.filter(inCorner).length, reviewers.filter(onFloor).length], [8, 2], "reviewers in the corner and on the floor");"#,
            )
        },
    );
    steps.step(
        "the office has 10 reviewers, 8 in the review corner and 2 on the floor",
        |world, _, _| {
            given(world, reviewers(10))?;
            ready(world)?;
            check(
                world,
                r#"same([reviewers.filter(inCorner).length, reviewers.filter(onFloor).length], [8, 2], "reviewers in the corner and on the floor");"#,
            )
        },
    );
    steps.step(
        "a reviewer in the corner leaves and 40 threads come in",
        |world, _, _| {
            becomes(world, |people| {
                people.retain(|p| p["id"] != json!("r0"));
                people.extend(many(40, "t", None));
            })
        },
    );
    steps.step("every thread has a desk on the floor", |world, _, _| {
        check(
            world,
            r#"same(others.length, 40, "how many threads there are"); for (const id of others) want(onFloor(id), id + " has none");"#,
        )
    });
    steps.step("every reviewer keeps its desk", |world, _, _| {
        check(world, "keep(reviewers);")
    });
    steps.step(
        "the office has 40 threads and a reviewer reading at a shelf",
        |world, _, _| {
            let mut reading = reviewer("r0", None);
            reading["activity"] = json!("reading");
            given(world, joined([many(40, "t", None), vec![reading]]))?;
            settled(world)?;
            check(
                world,
                r#"want(inCorner("r0"), "its desk is elsewhere"); runUntil(() => arrived(actor("r0")), 1500, "it never gets there"); same(actor("r0").goal.kind, "shelf", "where it is");"#,
            )
        },
    );
    steps.step("the office grows and it has a desk on the floor", |world, _, _| {
        check(
            world,
            r#"want(pods().length > before.pods, "it still has " + pods().length + " pods"); want(onFloor("r0"), "it has none");"#,
        )
    });
    steps.step("it reads on at the shelf", |world, _, _| {
        check(
            world,
            r#"runUntil(() => arrived(actor("r0")), 1500, "it never gets there"); same([actor("r0").goal.kind, actor("r0").goal.pose], ["shelf", "book"], "where it is and what it does");"#,
        )
    });
    steps.step(
        "the office has a reviewer working, planning",
        |world, _, _| {
            let mut planning = reviewer("r", None);
            planning["activity"] = json!("planning");
            given(world, vec![planning])
        },
    );
    steps.step(
        "the reviewer draws a checklist and a diff on the whiteboard in the review corner",
        |world, _, _| {
            settled(world)?;
            check(
                world,
                r##"
                const board = Object.values(viewsIn(page.boardViews)).find(b => b.modelData.review);
                same(actor("r").goal.board, board.modelData.key, "the whiteboard it goes to");
                const drawn = () => [...Array(board.children.length).keys()].map(i => board.children[i]).filter(m => m.visible && m.width > 0 && m.modelData);
                const diff = () => drawn().filter(m => m.x >= 22);
                same(diff().length, 0, "how much of the diff was there before");
                runUntil(() => arrived(actor("r")) && board.progress >= 1, 6000, "it does not finish the drawing");
                const boxes = drawn().filter(m => m.x === 1 && m.width === 3 && m.height === 3);
                const items = drawn().filter(m => m.x === 6);
                same([boxes.length, items.length], [3, 3], "the checklist's boxes and lines");
                const colors = diff().map(m => String(m.color));
                want(colors.includes("#3fa560") && colors.includes("#e05d5d"), "the diff's lines are " + colors);
                "##,
            )
        },
    );
}

fn register_projects(steps: &mut Steps) {
    steps.step(
        &format!(r"the project {Q} has the monogram {Q} in (\w+) in the sidebar"),
        |world, c, _| add_project(world, &c[0], Some(monogram(&c[1], &c[2]))),
    );
    steps.step(
        &format!("the project {Q} has the emoji {Q} in the sidebar"),
        |world, c, _| add_project(world, &c[0], Some(json!({"kind": "emoji", "emoji": c[1]}))),
    );
    steps.step(
        &format!("the project {Q} has a logo in the sidebar"),
        |world, c, _| {
            // The page first, so it is there while the logo still loads.
            open_page(world)?;
            let loads = Arc::new(AtomicBool::new(false));
            world.part::<Logo>().0 = loads.clone();
            world.mc.on_download("/api/assets/token", move |_| {
                // Given up on after a while, so a failed scenario still ends.
                for _ in 0..20_000 {
                    if loads.load(Ordering::Acquire) {
                        break;
                    }
                    std::thread::sleep(Duration::from_millis(1));
                }
                Download {
                    status: 200,
                    content_type: "image/svg+xml",
                    body: LOGO.as_bytes().to_vec(),
                }
            });
            add_favicon(&mut world.mc, &format!("/work/{}", c[0].as_str()));
            add_project(world, &c[0], None)?;
            let key = format!("{}:{}", world.mc.environment_id, c[0].as_str());
            world.wait_for_with(
                |w| w.state("projectIcons")[&key]["kind"] == json!("image"),
                |w| format!("{key} to have a logo in {}", show(&w.state("projectIcons"))),
            )
        },
    );
    steps.step(
        &format!("the office has a thread in {Q}(?:, which has no icon in the sidebar)?"),
        |world, c, _| {
            // Beside another project's, whose desk is not its.
            given(
                world,
                vec![
                    in_project(working("one", None), &c[0]),
                    in_project(working("two", None), "other"),
                ],
            )
        },
    );
    steps.step(
        &format!(r"its desk shows {Q} in (\w+), in pixels, on the back of its monitor or chair"),
        |world, c, _| {
            settled(world)?;
            check(
                world,
                &format!(
                    r#"
                    shows("one", {}, {});
                    const mark = markOf("one"), s = seat("one");
                    same([mark.width, mark.height, mark.children[0].smooth], [9, 7, false], "its size, and whether it is smoothed");
                    same(mark.x, s.x * 16 + 3, "how far along it is");
                    want(mark.y === s.deskY * 16 + 4 || mark.y === s.y * 16 + 5, "it is on neither, at " + mark.y);
                    "#,
                    json!(c[0]),
                    json!(tint(&c[1]))
                ),
            )
        },
    );
    steps.step(&format!("its desk shows {Q} in pixels"), |world, c, _| {
        settled(world)?;
        check(
            world,
            &format!(
                r#"
                const mark = markOf("one"), picture = mark.children[1];
                want(mark.visible && picture.visible, "its desk shows no emoji");
                same([mark.kind, picture.children[0].text], ["emoji", {}], "its mark");
                same([picture.layer.textureSize.width, picture.layer.textureSize.height, picture.layer.smooth], [9, 7, false], "the pixels it is drawn in");
                "#,
                json!(c[0])
            ),
        )
    });
    steps.step(
        "its desk shows the project's monogram in its colour until the logo loads",
        |world, _, _| {
            ready(world)?;
            let key = format!("{}:logo", world.mc.environment_id);
            let icon = world.state("projectIcons")[&key].clone();
            check(
                world,
                &format!(
                    r#"
                    const mark = markOf("one"), wanted = {};
                    want(mark.visible, "its desk shows no project");
                    same([mark.kind, mark.label, mark.tint], ["image", wanted.text, wanted.tint.toLowerCase()], "its mark");
                    want(!find("officeDeskLogo", mark).visible, "the logo shows before it loads");
                    want(pixels(mark.children[0], mark.tint, 0, 0, 9, 7) >= 7, "the monogram is not painted");
                    "#,
                    icon
                ),
            )
        },
    );
    steps.step("then the logo, a few pixels across", |world, _, _| {
        world.part::<Logo>().0.store(true, Ordering::Release);
        settled(world)?;
        check(
            world,
            r#"
            const logo = find("officeDeskLogo", markOf("one"));
            want(logo.visible, "the logo does not show");
            same([logo.width, logo.height, logo.sourceSize.width, logo.sourceSize.height, logo.smooth], [7, 7, 7, 7, false], "its size, and whether it is smoothed");
            "#,
        )
    });
    steps.step(&format!("its desk shows {Q}, uncoloured"), |world, c, _| {
        settled(world)?;
        check(
            world,
            &format!(r##"shows("one", {}, "#8b919e");"##, json!(c[0])),
        )
    });
    steps.step(
        &format!(r"the project {Q} gets the monogram {Q} in (\w+)"),
        |world, c, _| {
            remember(world)?;
            add_project(world, &c[0], Some(monogram(&c[1], &c[2])))
        },
    );
    steps.step(
        &format!(r"its desk shows {Q} in (\w+), and no other desk is drawn again"),
        |world, c, _| {
            settled(world)?;
            check(
                world,
                &format!(
                    r#"shows("one", {}, {}); same(page.markPaints - before.marks, 1, "how many desks were drawn");"#,
                    json!(c[0]),
                    json!(tint(&c[1]))
                ),
            )
        },
    );
    steps.step(
        &format!("the office has threads {Q} and {Q}"),
        |world, c, _| given(world, vec![working(&c[0], None), working(&c[1], None)]),
    );
    steps.step(&format!("{Q} leaves"), |world, c, _| {
        settled(world)?;
        check(
            world,
            &format!(
                r#"kept.mark = markOf({}); want(kept.mark.visible, "its desk shows no project");"#,
                json!(c[0])
            ),
        )?;
        becomes(world, |people| people.retain(|p| p["id"] != json!(c[0])))
    });
    steps.step("the desk being carried out shows no project", |world, _, _| {
        check(
            world,
            r#"
            same(page.jobs.length, 1, "how many desks are to go");
            want(!kept.mark.visible, "it does as it waits");
            runUntil(() => { want(!kept.mark.visible, "it does on its way"); return page.moves === 0; }, 3000, "it never goes");
            want(markOf(people[0].id).visible, "nor does the desk that stays");
            "#,
        )
    });
    steps.step(
        &format!("the office has 9 reviewers in {Q} and a thread in {Q}"),
        |world, c, _| {
            let mut people = vec![in_project(working("one", None), &c[1])];
            people.extend(reviewers(9).into_iter().map(|r| in_project(r, &c[0])));
            given(world, people)
        },
    );
    steps.step(
        "the desks of the 8 reviewers in the review corner show no project",
        |world, _, _| {
            settled(world)?;
            check(
                world,
                r#"
                const there = reviewers.filter(inCorner);
                same(there.length, 8, "how many are in the corner");
                for (const id of there) want(!markOf(id).visible, id + "'s does");
                "#,
            )
        },
    );
    steps.step(
        "neither does the desk of the reviewer at the pod next to it",
        |world, _, _| {
            check(
                world,
                r#"
                const spilt = reviewers.filter(onFloor);
                same(spilt.length, 1, "how many are out of the corner");
                same(apart(seat(spilt[0]).pod, corner()), besideCorner(), "how far from the corner it sits");
                want(!markOf(spilt[0]).visible, "it does");
                "#,
            )
        },
    );
    steps.step(
        &format!(r"the thread's desk shows {Q} in (\w+)"),
        |world, c, _| {
            check(
                world,
                &format!(r#"shows("one", {}, {});"#, json!(c[0]), json!(tint(&c[1]))),
            )
        },
    );
    steps.step(
        &format!("the office has a reviewer in {Q}"),
        |world, c, _| {
            add_project(world, &c[0], Some(monogram("AP", "blue")))?;
            given(world, vec![in_project(reviewer("r", None), &c[0])])
        },
    );
    steps.step(
        &format!("the card shows the project's sidebar icon beside {Q}"),
        |world, c, _| {
            let key = format!("{}:api", world.mc.environment_id);
            let icon = world.state("projectIcons")[&key].clone();
            expect!(!icon.is_null(), "the sidebar has no icon for {key}");
            check(
                world,
                &format!(
                    r#"
                    const icon = find("officeCardProjectIcon"), says = find("officeCardProject");
                    want(icon.visible && says.visible, "the card shows no project");
                    same(says.text, {}, "what it says");
                    const wanted = {icon};
                    for (const key of Object.keys(wanted)) same(icon.icon?.[key], wanted[key], "its icon's " + key);
                    want(icon.parent === says.parent && icon.x + icon.width <= says.x, "they are not side by side");
                    "#,
                    json!(c[0])
                ),
            )
        },
    );
}

/// Whether the project's logo may load: its download waits until a step says.
#[derive(Default)]
struct Logo(Arc<AtomicBool>);

const LOGO: &str = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"32\" height=\"32\"><rect width=\"32\" height=\"32\" fill=\"#e05d5d\"/></svg>";
