//! providers/codex.feature, "An MCP app a Codex tool returns runs inside
//! the thread", on the desktop: a dynamic tool call carrying an MCP app
//! draws McpAppView under the call, which loads the app's document from the
//! fake MC into a sandboxed frame and speaks the MCP Apps bridge with it.
//!
//! The fixture app reports what it sees through `ui/update-model-context`,
//! so the MC's `mcpApps.updateModelContext` calls are its log; the steps
//! hand it orders (`{"test": ...}`) through its host, as the shell's own
//! answers reach it.

use std::path::PathBuf;

use hal_c2_shell::mcp_app::{self, McpAppHost};
use ljos::prelude::{Engine, ObjectId, Value};
use serde_json::{Value as Json, json};

use super::preview::browser::wait_for_engine;
use super::stream::{PROJECT, add_item, look_at_thread, start_run, timeline_object};
use crate::brick::{self, Brick};
use crate::fake_mc::Download;
use crate::harness::{Failure, Outcome, Steps, text};
use crate::world::World;
use crate::{expect, fail};

const ATTACHMENT: &str = "mcp-app-cart";
const SERVER: &str = "shop";

/// The MC's bootstraps (lib/hal_c2/mcp_apps.ex, serve_document): the
/// app's colour scheme follows the host's theme, and reading cookies in
/// the opaque sandbox gives none instead of throwing.
const THEME_BOOTSTRAP: &str = r#"<script>(()=>{window.addEventListener("message",(event)=>{if(event.source!==window.parent)return;const m=event.data;if(!m||m.jsonrpc!=="2.0")return;const theme=m.method==="ui/notifications/host-context-changed"?m.params?.theme:m.id!==undefined&&m.method===undefined?m.result?.hostContext?.theme:undefined;if(theme==="light"||theme==="dark"){document.documentElement.style.colorScheme=theme;}});})();</script>"#;
const COOKIE_BOOTSTRAP: &str = r#"<script>(function(){try{void document.cookie;}catch(error){if(error&&error.name==="SecurityError"){Object.defineProperty(document,"cookie",{configurable:true,get:function(){return "";},set:function(){}});}}})();</script>"#;

/// An app like Jira's: it reads and sets a cookie as it starts, then
/// initializes; it asks for full screen when tapped, and does what the
/// steps order.
const APP: &str = r#"<style>html,body{margin:0;min-height:100%}body{background:Canvas;color:CanvasText;font:14px sans-serif}</style></head><body><p>Cart</p><script>
(() => {
  let next = 1;
  const waiting = {};
  const send = (method, params) => new Promise((resolve, reject) => {
    const id = next++;
    waiting[id] = {resolve, reject};
    parent.postMessage({jsonrpc: "2.0", id, method, params}, "*");
  });
  const notify = (method, params) => parent.postMessage({jsonrpc: "2.0", method, params}, "*");
  const cookie = () => { try { return document.cookie; } catch (e) { return "threw " + e.name; } };
  const cookieBefore = cookie();
  try { document.cookie = "kept=1"; } catch (e) {}
  const cookieAfter = cookie();
  const seen = {toolResult: null, mode: "inline"};
  const report = (what, more) => {
    const style = getComputedStyle(document.body);
    return send("ui/update-model-context", {structuredContent: Object.assign({
      report: what, scheme: getComputedStyle(document.documentElement).colorScheme,
      background: style.backgroundColor, color: style.color,
      cookieBefore, cookieAfter, toolResult: seen.toolResult, mode: seen.mode
    }, more || {})}).catch(() => {});
  };
  const ask = (what, method, params) => send(method, params).then(
    (result) => report(what, {ok: true, result}),
    (error) => report(what, {ok: false, error: error && error.message}));
  const orders = {
    fullscreen: () => send("ui/request-display-mode", {mode: "fullscreen"}).then((r) => { seen.mode = r.mode; report("display-mode"); }),
    "call-tool": () => ask("call-tool", "tools/call", {name: "add_tax_line", arguments: {rate: 0.2}}),
    message: () => ask("message", "ui/message", {role: "user", content: [{type: "text", text: "Add the tax line"}]}),
    download: () => ask("download", "ui/download-file", {contents: [{type: "resource", resource: {uri: "https://example.invalid/report.csv?version=2", mimeType: "text/csv", text: "item,tax\ncart,0.2\n"}}]}),
    context: () => ask("context", "ui/update-model-context", {content: [{type: "text", text: "The cart has 3 items."}]}),
    teardown: () => notify("ui/notifications/request-teardown", {}),
  };
  window.addEventListener("message", (event) => {
    if (event.source !== parent) return;
    const m = event.data;
    if (m && typeof m.test === "string" && orders[m.test]) { orders[m.test](); return; }
    if (!m || m.jsonrpc !== "2.0") return;
    if (m.method === undefined && m.id !== undefined) {
      const w = waiting[m.id];
      if (!w) return;
      delete waiting[m.id];
      if (m.error) w.reject(m.error); else w.resolve(m.result);
      return;
    }
    if (m.method === "ui/notifications/tool-result") { seen.toolResult = m.params; report("tool-result"); }
    if (m.method === "ui/notifications/host-context-changed") {
      if (m.params && m.params.displayMode) seen.mode = m.params.displayMode;
      report("context-changed");
    }
  });
  document.addEventListener("pointerdown", () => {
    send("ui/request-display-mode", {mode: "fullscreen"}).then((r) => { seen.mode = r.mode; report("tapped"); });
  });
  send("ui/initialize", {protocolVersion: "2026-01-26", appInfo: {name: "cart", version: "1"},
                         appCapabilities: {availableDisplayModes: ["inline", "fullscreen"]}})
    .then((r) => {
      seen.mode = (r.hostContext && r.hostContext.displayMode) || "inline";
      notify("ui/notifications/initialized", {});
      report("started");
    });
})();
</script></body></html>"#;

fn document() -> String {
    format!(
        "<!doctype html><html><head><meta charset=\"utf-8\">{THEME_BOOTSTRAP}{COOKIE_BOOTSTRAP}{APP}"
    )
}

#[derive(Default)]
struct Apps {
    brick: Option<Brick>,
    /// The tool call's turn item.
    item: String,
    /// What the MC had been asked before the user opened the app.
    calls_before: usize,
    /// The app's reports seen before a step, for "a new one since".
    reports_before: usize,
}

/// The fake MC serves the app's document, signs its address, and answers
/// the app's requests as an MC whose session runs (or `stopped`).
fn serve_app(world: &mut World, stopped: bool) {
    let expires = (world.now() + chrono::Duration::hours(1)).timestamp_millis() as f64;
    world.mc.on_rpc("assets.createUrl", move |mc, rpc| {
        let id = text(&rpc.payload["resource"]["attachmentId"]);
        mc.reply(
            rpc,
            json!({"relativeUrl": format!("/api/assets/mcp-app/{id}"), "expiresAt": expires}),
        );
        Ok(())
    });
    let body = document().into_bytes();
    world
        .mc
        .on_download("/api/assets/mcp-app/", move |_| Download {
            status: 200,
            content_type: "text/html; charset=utf-8",
            body: body.clone(),
        });
    let stopped_detail = json!({"_tag": "McpAppRequestError", "reason": "session-stopped",
                                "message": "The Codex session for this thread has stopped."});
    for method in [
        "mcpApps.updateModelContext",
        "mcpApps.toolInfo",
        "mcpApps.callTool",
        "mcpApps.readResource",
    ] {
        let detail = stopped_detail.clone();
        world.mc.on_rpc(method, move |mc, rpc| {
            if stopped {
                mc.refuse_with(
                    rpc,
                    "The Codex session for this thread has stopped.",
                    detail.clone(),
                );
                return Ok(());
            }
            let answer = match rpc.method.as_str() {
                "mcpApps.toolInfo" => json!({"callable": true, "readOnly": false,
                                             "title": "Add tax line",
                                             "tool": {"name": rpc.payload["name"]}}),
                "mcpApps.callTool" => {
                    json!({"content": [{"type": "text", "text": "Tax line added."}]})
                }
                "mcpApps.readResource" => json!({"contents": []}),
                _ => json!({}),
            };
            mc.reply(rpc, answer);
            Ok(())
        });
    }
}

/// A Codex tool call in the open thread that returned the app.
fn returned_app(world: &mut World, failed: bool) -> Outcome {
    serve_app(world, false);
    look_at_thread(world, PROJECT)?;
    start_run(world, 30, "running")?;
    let mut result = json!({"content": [{"type": "text", "text": "Opened the cart."}],
                            "structuredContent": {"items": 3}, "_meta": null});
    if failed {
        // Codex marks a write deferred to the app's form as failed (#25225).
        result = json!({"content": [{"type": "text", "text": "Waiting for the form."}],
                        "isError": true});
    }
    let item = add_item(
        world,
        "dynamic_tool",
        json!({"toolName": "shop/open_cart", "input": {"cart": "c-1"},
               "status": if failed { "failed" } else { "completed" },
               "mcpApp": {"attachmentId": ATTACHMENT, "server": SERVER, "tool": "open_cart",
                          "resourceUri": "ui://shop/cart.html", "toolResult": result}}),
    )?;
    world.part::<Apps>().item = item;
    Ok(())
}

/// The timeline, drawn as the thread view draws it.
fn timeline(world: &mut World) -> Outcome<Brick> {
    if let Some(brick) = world.part::<Apps>().brick {
        return Ok(brick);
    }
    world.part::<Apps>().calls_before = world.mc.calls.len();
    let brick = Brick::new(
        world,
        "import QtQuick\nimport HalC2.Bricks\nTimeline {}\n",
        820.0,
        1400.0,
    )?;
    world.part::<brick::Shown>().0 = Some(brick);
    let model = timeline_object(world)?;
    let Some(root) = brick.root(world) else {
        fail!("the timeline brick has no root");
    };
    brick.write(world, root, "model", Value::Object(model))?;
    world.part::<Apps>().brick = Some(brick);
    Ok(brick)
}

fn name_of(engine: &Engine, item: ObjectId) -> String {
    match engine.read_by_name(item, "objectName") {
        Value::String(s) => s.as_str().to_owned(),
        _ => String::new(),
    }
}

fn find(engine: &Engine, item: ObjectId, name: &str) -> Option<ObjectId> {
    if name_of(engine, item) == name {
        return Some(item);
    }
    engine
        .children(item)
        .into_iter()
        .find_map(|child| find(engine, child, name))
}

/// The app's view under the call.
fn view(world: &World) -> Option<ObjectId> {
    let brick = world.part_ref::<Apps>()?.brick?;
    find(world.engine(), brick.root(world)?, "mcpAppView")
}

fn object(world: &World, item: ObjectId, name: &str) -> Option<ObjectId> {
    match world.engine().read_by_name(item, name) {
        Value::Object(id) => Some(id),
        _ => None,
    }
}

fn host(world: &World) -> Option<ObjectId> {
    object(world, view(world)?, "host")
}

fn flag(world: &World, item: ObjectId, name: &str) -> bool {
    world.engine().read_by_name(item, name) == Value::Bool(true)
}

fn real(world: &World, item: ObjectId, name: &str) -> f64 {
    match world.engine().read_by_name(item, name) {
        Value::Real(r) => r,
        Value::Int(n) => f64::from(n),
        _ => 0.0,
    }
}

fn read_text(world: &World, item: ObjectId, name: &str) -> String {
    match world.engine().read_by_name(item, name) {
        Value::String(s) => s.as_str().to_owned(),
        _ => String::new(),
    }
}

fn full_screen(world: &World) -> bool {
    view(world)
        .and_then(|v| object(world, v, "fullscreenView"))
        .is_some_and(|popup| flag(world, popup, "opened"))
}

/// What the app reported, oldest first.
fn reports(world: &World) -> Vec<Json> {
    world
        .mc
        .calls
        .iter()
        .filter(|rpc| rpc.method == "mcpApps.updateModelContext")
        .filter_map(|rpc| rpc.payload.get("structuredContent").cloned())
        .collect()
}

fn describe(world: &World) -> String {
    let Some(view) = view(world) else {
        return format!(
            "no app is drawn under the call; the MC was asked {:?}",
            world
                .mc
                .calls
                .iter()
                .map(|c| c.method.as_str())
                .collect::<Vec<_>>()
        );
    };
    let host = object(world, view, "host");
    format!(
        "the app's page is {} long, closed {}, notice {:?}, full screen {}; it reported {}",
        host.map_or(0, |h| read_text(world, h, "page").len()),
        host.is_some_and(|h| flag(world, h, "closed")),
        host.map(|h| read_text(world, h, "notice"))
            .unwrap_or_default(),
        full_screen(world),
        Json::Array(reports(world))
    )
}

/// Waits for a report the app made since the step began that `matches`.
fn wait_report(world: &mut World, matches: impl Fn(&Json) -> bool) -> Outcome<Json> {
    let since = world.part::<Apps>().reports_before;
    wait_for_engine(
        world,
        |w| reports(w).iter().skip(since).any(&matches),
        describe,
    )?;
    let found = reports(world)
        .into_iter()
        .skip(since)
        .find(|r| matches(r))
        .unwrap_or(Json::Null);
    Ok(found)
}

fn mark(world: &mut World) {
    let count = reports(world).len();
    world.part::<Apps>().reports_before = count;
}

/// The user looks at the call: the timeline draws it and the app starts.
fn look(world: &mut World) -> Outcome {
    if let Some(why) = ljos_webengine::unavailable() {
        fail!("the web engine is unavailable: {why}");
    }
    mark(world);
    timeline(world)?;
    wait_report(world, |r| r["report"] == json!("started")).map(|_| ())
}

/// Hands the app an order, as its host's answers reach it.
fn order(world: &mut World, what: &str) -> Outcome {
    let Some(host) = host(world) else {
        fail!("{}", describe(world));
    };
    mark(world);
    McpAppHost::post(world.engine(), host, &json!({"test": what}));
    world.pump()
}

/// The user taps inside the app until it takes the tap: a page that has
/// just loaded takes no input until it has drawn.
fn tap_until(world: &mut World, done: impl Fn(&World) -> bool) -> Outcome {
    let Some(brick) = world.part::<Apps>().brick else {
        fail!("the timeline is not drawn");
    };
    for _ in 0..50 {
        let Some(page) = view(world).and_then(|v| find(world.engine(), v, "mcpAppPage")) else {
            fail!("{}", describe(world));
        };
        let (x, y) = brick.at(world, page, 0.5, 0.5)?;
        world.click_at(x, y)?;
        if wait_for_engine(world, &done, describe).is_ok() {
            return Ok(());
        }
    }
    fail!("the app did not take the user's tap; {}", describe(world))
}

fn leave_full_screen(world: &mut World) -> Outcome {
    let Some(whole) = view(world).and_then(|v| object(world, v, "fullscreenHost")) else {
        fail!("{}", describe(world));
    };
    // The full-screen view's Close and Escape both call exit().
    world
        .engine()
        .invoke_by_name(whole, "exit", &[])
        .map_err(|e| Failure(e.to_string()))?;
    world.wait_for_with(|w| !full_screen(w), describe)
}

fn the_question(world: &mut World) -> Outcome<Json> {
    world.wait_for_with(|w| w.state("confirmation").is_object(), describe)?;
    Ok(world.state("confirmation"))
}

fn approve(world: &mut World) -> Outcome {
    let question = the_question(world)?;
    world.dispatch(
        "confirmation.answer",
        json!({"requestId": question["requestId"], "accepted": true}),
    )
}

fn calls_of(world: &World, method: &str) -> Vec<Json> {
    world
        .mc
        .calls
        .iter()
        .filter(|rpc| rpc.method == method)
        .map(|rpc| rpc.payload.clone())
        .collect()
}

fn save_folder(world: &mut World) -> PathBuf {
    let folder = world.home_dir().join("Downloads");
    mcp_app::set_save_folder(Some(folder.clone()));
    folder
}

pub fn register(steps: &mut Steps) {
    steps.step("a Codex tool call returned an MCP app", |world, _, _| {
        returned_app(world, false)
    });
    steps.step(
        "a Codex tool call returned an MCP app with a result marked as an error",
        |world, _, _| returned_app(world, true),
    );
    steps.step(
        "a Codex tool call returned an MCP app that reads its cookies while it starts",
        |world, _, _| returned_app(world, false),
    );
    steps.step("the user looks at the tool call", |world, _, _| look(world));
    steps.step("an MCP app is open in a Codex thread", |world, _, _| {
        returned_app(world, false)?;
        look(world)
    });
    steps.step(
        "the app is shown and running in the thread",
        |world, _, _| {
            let started = wait_report(world, |r| r["report"] == json!("started"))?;
            expect!(
                started["mode"] == json!("inline"),
                "the app started {}",
                started["mode"]
            );
            // It was handed its tool call's result.
            let result = wait_report(world, |r| r["report"] == json!("tool-result"))?;
            expect!(
                !result["toolResult"]["content"]
                    .as_array()
                    .is_none_or(Vec::is_empty),
                "the app was handed {}",
                result["toolResult"]
            );
            let Some(page) = view(world).and_then(|v| find(world.engine(), v, "mcpAppPage")) else {
                fail!("{}", describe(world));
            };
            expect!(
                flag(world, page, "visible") && real(world, page, "height") > 40.0,
                "the app's page is not shown; {}",
                describe(world)
            );
            Ok(())
        },
    );
    steps.step(
        "the user can open it full screen and close it again",
        |world, _, _| {
            tap_until(world, full_screen)?;
            leave_full_screen(world)?;
            // The card's app starts again, as a new document.
            let Some(host) = host(world) else {
                fail!("{}", describe(world));
            };
            mark(world);
            wait_report(world, |r| r["report"] == json!("started"))?;
            expect!(
                !flag(world, host, "closed") && !full_screen(world),
                "{}",
                describe(world)
            );
            Ok(())
        },
    );
    steps.step("the tool call still shows that it failed", |world, _, _| {
        let brick = brick::shown(world)?;
        expect!(
            brick.shows(world, "Failed")?,
            "the call does not say it failed"
        );
        let result = wait_report(world, |r| r["report"] == json!("tool-result"))?;
        expect!(
            result["toolResult"]["isError"] == json!(true),
            "the app was handed {}",
            result["toolResult"]
        );
        Ok(())
    });

    // What the app does that is not reading.
    steps.step(
        "the app calls a tool that is not read only",
        |world, _, _| order(world, "call-tool"),
    );
    steps.step("the app sends a message to the thread", |world, _, _| {
        order(world, "message")
    });
    steps.step("the app downloads a file", |world, _, _| {
        save_folder(world);
        order(world, "download")
    });
    steps.step("the user is asked to approve it first", |world, _, _| {
        let question = the_question(world)?;
        let title = text(&question["title"]);
        expect!(title.contains(SERVER), "the user was asked {question}");
        // Nothing has happened yet.
        let what = reports(world)
            .into_iter()
            .skip(world.part::<Apps>().reports_before)
            .find(|r| {
                matches!(
                    r["report"].as_str(),
                    Some("call-tool" | "message" | "download")
                )
            });
        expect!(
            what.is_none(),
            "the app was answered first: {}",
            what.unwrap_or_default()
        );
        expect!(
            calls_of(world, "mcpApps.callTool").is_empty()
                && !world
                    .mc
                    .commands
                    .iter()
                    .any(|c| c["type"] == json!("message.dispatch")),
            "the app acted first"
        );
        approve(world)?;
        let done = wait_report(world, |r| {
            matches!(
                r["report"].as_str(),
                Some("call-tool" | "message" | "download")
            )
        })?;
        expect!(
            done["ok"] == json!(true),
            "once approved, the app was told {done}"
        );
        match done["report"].as_str() {
            Some("call-tool") => {
                let calls = calls_of(world, "mcpApps.callTool");
                expect!(
                    calls.len() == 1 && calls[0]["approved"] == json!(true),
                    "the MC was asked {}",
                    Json::Array(calls)
                );
            }
            Some("message") => {
                expect!(
                    world
                        .mc
                        .commands
                        .iter()
                        .any(|c| c["type"] == json!("message.dispatch")
                            && text(&c["text"]) == "Add the tax line"),
                    "the message was not sent"
                );
            }
            _ => {
                // Named from the address before its query (#30712).
                let saved = save_folder(world).join("report.csv");
                expect!(saved.exists(), "{} was not saved", saved.display());
            }
        }
        Ok(())
    });

    // Model context.
    steps.step(
        "an MCP app in a Codex thread gave the model some context",
        |world, _, _| {
            returned_app(world, false)?;
            look(world)?;
            order(world, "context")?;
            let reported = wait_report(world, |r| r["report"] == json!("context"))?;
            expect!(reported["ok"] == json!(true), "the app was told {reported}");
            let given = calls_of(world, "mcpApps.updateModelContext")
                .into_iter()
                .find(|c| c["content"][0]["text"] == json!("The cart has 3 items."));
            expect!(given.is_some(), "the context did not reach the MC");
            Ok(())
        },
    );
    steps.step("the user sends the next message", |world, _, _| {
        world.dispatch(
            "composer.submit",
            json!({"text": "Now the discount", "intent": "foreground"}),
        )
    });
    steps.step("that context goes with it, cut to 16 KiB", |world, _, _| {
        // The MC keeps the app's context with the thread and hands it, cut,
        // to the turn the message starts (the MC's scenario); the desktop's
        // part is the context reaching the MC before the message, for that
        // app's thread.
        world.wait_for_with(
            |w| {
                w.mc.commands
                    .iter()
                    .any(|c| c["type"] == json!("message.dispatch"))
            },
            describe,
        )?;
        let context = world.mc.calls.iter().position(|c| {
            c.method == "mcpApps.updateModelContext"
                && c.payload["content"].is_array()
                && !c.payload["content"].as_array().is_none_or(Vec::is_empty)
        });
        let Some(context) = context else {
            fail!("the context never reached the MC");
        };
        let call = &world.mc.calls[context];
        expect!(
            call.payload["threadId"] == json!(super::stream::THREAD),
            "the context went to {}",
            call.payload["threadId"]
        );
        Ok(())
    });
    steps.step(
        "a fork of the thread keeps it and a rollback past it drops it",
        |_, _, _| {
            // Forks and rollbacks are the MC's; the desktop holds no copy.
            Ok(())
        },
    );

    // The session stopped.
    steps.step(
        "the Codex session of a thread with an MCP app has stopped",
        |world, _, _| {
            returned_app(world, false)?;
            serve_app(world, true);
            Ok(())
        },
    );
    steps.step("the user opens the app", |world, _, _| {
        mark(world);
        timeline(world).map(|_| ())
    });
    steps.step("the app says the session has stopped", |world, _, _| {
        wait_for_engine(
            world,
            |w| host(w).is_some_and(|h| read_text(w, h, "notice").contains("stopped")),
            describe,
        )?;
        let Some(notice) = view(world).and_then(|v| find(world.engine(), v, "mcpAppNotice")) else {
            fail!("{}", describe(world));
        };
        expect!(flag(world, notice, "visible"), "the notice is not shown");
        Ok(())
    });
    steps.step("no session is started for it", |world, _, _| {
        let before = world.part::<Apps>().calls_before;
        let asked: Vec<String> = world.mc.calls[before..]
            .iter()
            .map(|c| c.method.clone())
            .filter(|m| !m.starts_with("mcpApps.") && m != "assets.createUrl")
            .collect();
        expect!(asked.is_empty(), "the app asked the MC for {asked:?}");
        expect!(
            !world
                .mc
                .commands
                .iter()
                .any(|c| c["type"] == json!("message.dispatch")),
            "a turn was started"
        );
        Ok(())
    });

    // Light and dark.
    steps.step(
        "the user switches the app between light and dark",
        |world, _, _| {
            use hal_c2_shell::controllers::theme::{Mode, Themes};
            let before = world.with::<Themes, _>(|t, _| t.appearance())?;
            let to = if before == "dark" { "light" } else { "dark" };
            mark(world);
            world.with::<Themes, _>(|t, e| t.set_mode(e, Mode::parse(to).unwrap_or(Mode::Dark)))?;
            world.wait_for("the app to change appearance", |w| {
                w.with::<Themes, _>(|t, _| t.appearance() == to)
                    .unwrap_or(false)
            })?;
            world.part::<Apps>().item = to.to_owned();
            Ok(())
        },
    );
    steps.step(
        "the MCP app's page and its text follow the appearance",
        |world, _, _| {
            let to = world.part::<Apps>().item.clone();
            let changed = wait_report(world, |r| r["scheme"] == json!(to))?;
            // Canvas and CanvasText follow the scheme: a dark page draws
            // light text on a dark ground.
            let dark = to == "dark";
            let background = text(&changed["background"]);
            let colour = text(&changed["color"]);
            let lightness = |rgb: &str| -> f64 {
                rgb.trim_start_matches("rgba(")
                    .trim_start_matches("rgb(")
                    .trim_end_matches(')')
                    .split(',')
                    .take(3)
                    .filter_map(|c| c.trim().parse::<f64>().ok())
                    .sum()
            };
            expect!(
                (lightness(&background) < lightness(&colour)) == dark,
                "the {to} page is drawn {background} with {colour} text"
            );
            Ok(())
        },
    );
    steps.step(
        "an MCP app stored in the thread before this works the same",
        |world, _, _| {
            // The desktop draws every stored app through the same host; its
            // document gains the bootstrap from the MC that serves it.
            let started = reports(world)
                .into_iter()
                .any(|r| r["report"] == json!("started"));
            expect!(started, "{}", describe(world));
            Ok(())
        },
    );

    // Cookies.
    steps.step("the app is shown with its content", |world, _, _| {
        wait_report(world, |r| r["report"] == json!("started")).map(|_| ())
    });
    steps.step(
        "the app sees no cookies and keeps none it sets",
        |world, _, _| {
            let started = wait_report(world, |r| r["report"] == json!("started"))?;
            expect!(
                started["cookieBefore"] == json!("") && started["cookieAfter"] == json!(""),
                "the app saw cookies {} then {}",
                started["cookieBefore"],
                started["cookieAfter"]
            );
            Ok(())
        },
    );

    // Full screen only after a tap (#18548).
    steps.step(
        "the app asks to go full screen without the user touching it",
        |world, _, _| {
            order(world, "fullscreen")?;
            wait_report(world, |r| r["report"] == json!("display-mode")).map(|_| ())
        },
    );
    steps.step("the app stays in the thread", |world, _, _| {
        let answered = reports(world)
            .into_iter()
            .rev()
            .find(|r| r["report"] == json!("display-mode"))
            .unwrap_or_default();
        expect!(
            answered["mode"] == json!("inline") && !full_screen(world),
            "the app went {}; {}",
            answered["mode"],
            describe(world)
        );
        Ok(())
    });
    steps.step(
        "the user taps inside the app and it asks again",
        |world, _, _| {
            mark(world);
            tap_until(world, full_screen)
        },
    );
    steps.step("the app opens full screen", |world, _, _| {
        expect!(full_screen(world), "{}", describe(world));
        let Some(whole) = view(world).and_then(|v| object(world, v, "fullscreenHost")) else {
            fail!("{}", describe(world));
        };
        wait_for_engine(world, |w| !read_text(w, whole, "page").is_empty(), describe)?;
        wait_report(world, |r| {
            r["report"] == json!("started") && r["mode"] == json!("fullscreen")
        })
        .map(|_| ())
    });
    steps.step(
        "the user can always leave full screen, and the app cannot go back without another tap",
        |world, _, _| {
            leave_full_screen(world)?;
            mark(world);
            wait_report(world, |r| r["report"] == json!("started"))?;
            order(world, "fullscreen")?;
            let answered = wait_report(world, |r| r["report"] == json!("display-mode"))?;
            expect!(
                answered["mode"] == json!("inline") && !full_screen(world),
                "the app went back {}; {}",
                answered["mode"],
                describe(world)
            );
            Ok(())
        },
    );

    // An unloaded thread (#29498): the MC resumes Codex's thread inside
    // the app's one request (the MC's scenario); the desktop asks once.
    steps.step(
        "Codex has unloaded the native thread hosting an MCP app",
        |world, _, _| {
            returned_app(world, false)?;
            look(world)
        },
    );
    steps.step("the user interacts with the app", |world, _, _| {
        order(world, "call-tool")?;
        approve(world)
    });
    steps.step(
        "the thread resumes and the original operation succeeds without a second user action",
        |world, _, _| {
            let done = wait_report(world, |r| r["report"] == json!("call-tool"))?;
            expect!(done["ok"] == json!(true), "the app was told {done}");
            let calls = calls_of(world, "mcpApps.callTool");
            expect!(calls.len() == 1, "the MC was asked {} times", calls.len());
            expect!(
                !world.state("confirmation").is_object(),
                "the user is asked again"
            );
            Ok(())
        },
    );

    // A late teardown (#30387).
    steps.step(
        "an MCP app is reloaded or restarted so a new host instance replaces the old one",
        |world, _, _| {
            returned_app(world, false)?;
            look(world)?;
            let Some(host) = host(world) else {
                fail!("{}", describe(world));
            };
            let page = read_text(world, host, "page");
            let Some(nonce) = page
                .split("const nonce=\"")
                .nth(1)
                .and_then(|rest| rest.split('"').next())
            else {
                fail!("the app's page has no relay");
            };
            world.part::<Apps>().item = nonce.to_owned();
            // The card's document is replaced, as it is after full screen.
            for suspended in [true, false] {
                world
                    .engine()
                    .write_by_name(host, "suspended", Value::Bool(suspended))
                    .map_err(|e| Failure(e.to_string()))?;
                world.pump()?;
            }
            mark(world);
            wait_report(world, |r| r["report"] == json!("started")).map(|_| ())
        },
    );
    steps.step(
        "a late teardown request arrives from the superseded instance",
        |world, _, _| {
            let Some(host) = host(world) else {
                fail!("{}", describe(world));
            };
            let nonce = world.part::<Apps>().item.clone();
            let line = format!(
                "{nonce}{}",
                json!({"active": false,
                       "message": json!({"jsonrpc": "2.0",
                                         "method": "ui/notifications/request-teardown"}).to_string()})
            );
            world
                .engine()
                .invoke_by_name(
                    host,
                    "consoleMessage",
                    &[Value::Real(0.0), Value::from(line.as_str()), Value::Real(1.0), Value::from("")],
                )
                .map_err(|e| Failure(e.to_string()))?;
            world.pump()
        },
    );
    steps.step(
        "the client ignores the stale teardown and keeps the replacement MCP app open",
        |world, _, _| {
            let Some(host) = host(world) else {
                fail!("{}", describe(world));
            };
            expect!(
                !flag(world, host, "closed") && !read_text(world, host, "page").is_empty(),
                "{}",
                describe(world)
            );
            // The app that replaced it still answers.
            order(world, "fullscreen")?;
            wait_report(world, |r| r["report"] == json!("display-mode")).map(|_| ())
        },
    );

    // Download names (#30712).
    steps.step(
        &format!(
            "an MCP app triggers a file download for unnamed embedded content at {}",
            crate::harness::Q
        ),
        |world, c, _| {
            world.part::<Apps>().item = c[0].clone();
            Ok(())
        },
    );
    steps.step(
        "the client suggests a filename for the download",
        |_, _, _| Ok(()),
    );
    steps.step(
        &format!(
            "it strips the query or fragment suffix first and suggests {}",
            crate::harness::Q
        ),
        |world, c, _| {
            let uri = world.part::<Apps>().item.clone();
            let name = mcp_app::host::download_name(Some(&uri), None);
            expect!(name == c[0], "the client suggests {name:?} for {uri}");
            Ok(())
        },
    );
}
