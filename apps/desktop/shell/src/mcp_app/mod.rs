//! An MCP app a tool call returned, run in the thread (McpAppView): the
//! app's document sits in a sandboxed iframe inside a small host page the
//! view's WebEngineView loads, and [`host::Host`] speaks the MCP Apps
//! bridge with it.
//!
//! Ljós's web engine has no page-to-host channel, so the host page relays
//! what the app posts through the console, each line marked with the load's
//! nonce ([`McpAppHost::console_message`]); the shell answers by running
//! `__halc2Post` in the page. A new load gets a new nonce, which is how a
//! document that was replaced is no longer heard.

pub mod host;

use std::cell::{Cell, RefCell};
use std::path::PathBuf;
use std::rc::Rc;

use ljos::prelude::{Atom, Cx, Engine, EngineError, ObjectId, QmlObject, Value, qml_impl};
use serde_json::{Map, json};

use crate::bridge::Bridge;
use crate::controller;
use crate::controllers::composer::Composer;
use crate::controllers::menus::Menus;
use crate::json::{self, Json};
use crate::mc::McError;

use host::{Download, Effect, Host, Request};

/// What a tool call reports back once the MC answers.
type ToolDone = Box<dyn FnOnce(&Engine, Result<Json, String>)>;

/// What the app's card may be told to be, inline.
pub const MIN_HEIGHT: f64 = 80.0;
pub const MAX_HEIGHT: f64 = 640.0;

/// The iframe's sandbox: the MC serves the document with the same one.
const SANDBOX: &str = "allow-scripts allow-forms allow-popups allow-downloads";

pub const DECLINED: &str = "Declined by the user.";

fn warn(engine: &Engine, result: Result<(), EngineError>) {
    if let Err(e) = result {
        engine.log(ljos::prelude::LogLevel::Warning, "McpApp", e.to_string());
    }
}

thread_local! {
    static SAVE_FOLDER: RefCell<Option<PathBuf>> = const { RefCell::new(None) };
    static NONCES: Cell<u64> = const { Cell::new(0) };
}

/// Where apps' downloads are saved; None: the user's downloads folder.
pub fn set_save_folder(folder: Option<PathBuf>) {
    SAVE_FOLDER.with(|f| *f.borrow_mut() = folder);
}

fn nonce() -> String {
    use std::hash::{BuildHasher, Hasher};
    let count = NONCES.with(|n| {
        n.set(n.get() + 1);
        n.get()
    });
    let mut hasher = std::collections::hash_map::RandomState::new().build_hasher();
    hasher.write_u64(count);
    if let Ok(now) = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH) {
        hasher.write_u128(now.as_nanos());
    }
    format!("halc2-mcp-{:016x}{count:x}:", hasher.finish())
}

fn html_attribute(text: &str) -> String {
    text.replace('&', "&amp;")
        .replace('"', "&quot;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

/// A script literal for `value`, safe inside a `<script>`.
fn script_literal(value: &Json) -> String {
    value
        .to_string()
        .replace("</", "<\\/")
        .replace('\u{2028}', "\\u2028")
        .replace('\u{2029}', "\\u2029")
}

/// The page the view loads: the app at `url` in a sandboxed frame, and the
/// relay that logs what it posts under `nonce`. A tap inside the app gives
/// the host page transient activation too, which is what `active` reads.
pub fn host_page(url: &str, nonce: &str) -> String {
    format!(
        r#"<!doctype html><html><head><meta charset="utf-8"><style>html,body{{margin:0;height:100%;overflow:hidden;background:transparent}}iframe{{border:0;width:100%;height:100%;display:block}}</style></head><body><iframe id="app" sandbox="{SANDBOX}" src="{src}"></iframe><script>(()=>{{const nonce={nonce};const frame=document.getElementById("app");window.addEventListener("message",(event)=>{{if(event.source!==frame.contentWindow)return;let message;try{{message=JSON.stringify(event.data);}}catch(_){{return;}}if(typeof message!=="string")return;const active=!!(navigator.userActivation&&navigator.userActivation.isActive);console.log(nonce+JSON.stringify({{active,message}}));}});window.__halc2Post=(message)=>{{if(frame.contentWindow)frame.contentWindow.postMessage(message,"*");}};}})();</script></body></html>"#,
        src = html_attribute(url),
        nonce = script_literal(&json!(nonce)),
    )
}

/// What runs in the host page to hand the app `message`.
pub fn post_script(message: &Json) -> String {
    format!(
        "window.__halc2Post&&window.__halc2Post({})",
        script_literal(message)
    )
}

/// A relayed line: what the app posted, and whether a tap was behind it.
/// None when `line` is not this load's.
pub fn relayed(line: &str, nonce: &str) -> Option<(Json, bool)> {
    let rest = line.strip_prefix(nonce)?;
    let wrapper: Json = serde_json::from_str(rest).ok()?;
    let message = serde_json::from_str(wrapper.get("message")?.as_str()?).ok()?;
    Some((
        message,
        wrapper.get("active").and_then(Json::as_bool) == Some(true),
    ))
}

/// The inline card's height for content `height` tall.
pub fn card_height(height: f64) -> f64 {
    if height.is_finite() {
        height.round().clamp(MIN_HEIGHT, MAX_HEIGHT)
    } else {
        MIN_HEIGHT
    }
}

struct Inner {
    host: RefCell<Host>,
    nonce: RefCell<String>,
}

/// One app's view of it: made by McpAppView beside its WebEngineView.
/// `app` is the timeline entry's `mcpApp` ({appUrl, server, tool,
/// toolInput, toolResult, itemId, threadKey}); a view `fullscreen` is the
/// app's full-screen one.
#[derive(QmlObject)]
#[qml(module = "HalC2.Shell", name = "McpAppHost")]
pub struct McpAppHost {
    #[qml(notify, write = Self::keep_app)]
    app: Value,
    /// "light" or "dark".
    #[qml(notify, write = Self::keep_theme)]
    theme: Atom,
    #[qml(notify)]
    fullscreen: bool,
    /// The view is not showing the app (its full-screen view is): no page
    /// runs until it shows again, as a new document.
    #[qml(notify, write = Self::keep_suspended)]
    suspended: bool,
    /// The page the view loads, empty for none.
    #[qml(readonly, notify)]
    page: Atom,
    /// The card's height, from what the app says of its content.
    #[qml(readonly, notify)]
    content_height: f64,
    /// The app asked to be closed (inline); the view offers to reopen it.
    #[qml(readonly, notify)]
    closed: bool,
    /// Why the app cannot work now, such as its session having stopped.
    #[qml(readonly, notify)]
    notice: Atom,
    #[qml(skip)]
    inner: Rc<Inner>,
}

impl std::fmt::Debug for McpAppHost {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("McpAppHost").finish_non_exhaustive()
    }
}

impl Default for McpAppHost {
    fn default() -> Self {
        McpAppHost {
            app: Value::Null,
            theme: Atom::new("light"),
            fullscreen: false,
            suspended: false,
            page: Atom::new(""),
            content_height: 320.0,
            closed: false,
            notice: Atom::new(""),
            inner: Rc::new(Inner {
                host: RefCell::new(Host::new()),
                nonce: RefCell::new(String::new()),
            }),
        }
    }
}

pub fn register(engine: &Engine) {
    engine.register_module(ljos::module!("HalC2.Shell" 1.0 => [McpAppHost]));
}

fn inner_of(engine: &Engine, obj: ObjectId) -> Option<Rc<Inner>> {
    engine.with::<McpAppHost, _>(obj, |h| h.inner.clone()).ok()
}

fn app_of(engine: &Engine, obj: ObjectId) -> Json {
    engine
        .with::<McpAppHost, _>(obj, |h| h.app.clone())
        .map(|app| json::from_value(engine, &app))
        .unwrap_or(Json::Null)
}

fn text(value: &Json, key: &str) -> String {
    value
        .get(key)
        .and_then(Json::as_str)
        .unwrap_or_default()
        .to_owned()
}

fn context_of(engine: &Engine, obj: ObjectId) -> Map<String, Json> {
    let (theme, fullscreen) = engine
        .with::<McpAppHost, _>(obj, |h| (h.theme.as_str().to_owned(), h.fullscreen))
        .unwrap_or_else(|_| ("light".into(), false));
    let mut context = Map::new();
    context.insert("theme".into(), json!(theme));
    context.insert(
        "displayMode".into(),
        json!(if fullscreen { "fullscreen" } else { "inline" }),
    );
    context.insert(
        "availableDisplayModes".into(),
        json!(["inline", "fullscreen"]),
    );
    context.insert("platform".into(), json!("desktop"));
    context
}

fn set<T: ljos::prelude::LjosValue>(
    engine: &Engine,
    obj: ObjectId,
    property: ljos::prelude::Prop<T>,
    value: T,
) {
    warn(engine, engine.set_internal(obj, property, value));
}

impl McpAppHost {
    fn keep_app(cx: &Cx, app: Value) -> Option<Value> {
        let obj = cx.this;
        cx.engine.call_at(cx.engine.now(), move |engine| {
            McpAppHost::load(engine, obj);
        });
        Some(app)
    }

    fn keep_theme(cx: &Cx, theme: Atom) -> Option<Atom> {
        let theme = match theme.as_str() {
            "dark" => theme,
            _ => Atom::new("light"),
        };
        let obj = cx.this;
        cx.engine.call_at(cx.engine.now(), move |engine| {
            let Some(inner) = inner_of(engine, obj) else {
                return;
            };
            let context = context_of(engine, obj);
            let effects = inner.host.borrow_mut().context_changed(&context);
            McpAppHost::run(engine, obj, effects);
        });
        Some(theme)
    }

    fn keep_suspended(cx: &Cx, suspended: bool) -> Option<bool> {
        let obj = cx.this;
        cx.engine.call_at(cx.engine.now(), move |engine| {
            McpAppHost::load(engine, obj);
        });
        Some(suspended)
    }

    /// Loads the app as a new document (or none while suspended or closed):
    /// the one before it is no longer heard.
    pub fn load(engine: &Engine, obj: ObjectId) {
        let Some(inner) = inner_of(engine, obj) else {
            return;
        };
        let app = app_of(engine, obj);
        let (suspended, closed) = engine
            .with::<McpAppHost, _>(obj, |h| (h.suspended, h.closed))
            .unwrap_or((true, true));
        {
            let mut host = inner.host.borrow_mut();
            host.reload();
            let arguments = app.get("toolInput").cloned().unwrap_or(json!({}));
            let result = app.get("toolResult").cloned().filter(|r| !r.is_null());
            host.set_tool_call(arguments, result);
        }
        let url = text(&app, "appUrl");
        let page = if suspended || closed || url.is_empty() {
            *inner.nonce.borrow_mut() = String::new();
            String::new()
        } else {
            let nonce = nonce();
            *inner.nonce.borrow_mut() = nonce.clone();
            host_page(&url, &nonce)
        };
        set(engine, obj, McpAppHost::PAGE, Atom::new(&page));
    }

    /// Hands the app document `message`, as the shell's answers reach it.
    pub fn post(engine: &Engine, obj: ObjectId, message: &Json) {
        warn(
            engine,
            McpAppHost::emit_post_requested(
                &Cx::new(engine, obj),
                Atom::new(&post_script(message)),
            ),
        );
    }

    /// Runs what the bridge asked for.
    fn run(engine: &Engine, obj: ObjectId, effects: Vec<Effect>) {
        let Some(inner) = inner_of(engine, obj) else {
            return;
        };
        let generation = inner.host.borrow().generation();
        let fullscreen = engine
            .with::<McpAppHost, _>(obj, |h| h.fullscreen)
            .unwrap_or(false);
        for effect in effects {
            match effect {
                Effect::Post(message) => McpAppHost::post(engine, obj, &message),
                Effect::Resize { height } => {
                    if !fullscreen {
                        set(engine, obj, McpAppHost::CONTENT_HEIGHT, card_height(height));
                    }
                }
                Effect::Teardown => McpAppHost::leave(engine, obj),
                Effect::Ask { id, request } => {
                    McpAppHost::ask(engine, obj, generation, id, request);
                }
            }
        }
    }

    /// The app or the user closed it: the full-screen view leaves full
    /// screen, the inline one closes the app.
    fn leave(engine: &Engine, obj: ObjectId) {
        let fullscreen = engine
            .with::<McpAppHost, _>(obj, |h| h.fullscreen)
            .unwrap_or(false);
        if fullscreen {
            warn(
                engine,
                McpAppHost::emit_exit_requested(&Cx::new(engine, obj)),
            );
        } else {
            set(engine, obj, McpAppHost::CLOSED, true);
            McpAppHost::load(engine, obj);
        }
    }

    fn answer(
        engine: &Engine,
        obj: ObjectId,
        generation: u64,
        id: &Json,
        result: Result<Json, String>,
    ) {
        let Some(inner) = inner_of(engine, obj) else {
            return;
        };
        let effects = inner.host.borrow_mut().answer(generation, id, result);
        McpAppHost::run(engine, obj, effects);
    }

    fn ask(engine: &Engine, obj: ObjectId, generation: u64, id: Json, request: Request) {
        let app = app_of(engine, obj);
        let server = text(&app, "server");
        let done = move |engine: &Engine, result: Result<Json, String>| {
            McpAppHost::answer(engine, obj, generation, &id, result);
        };
        match request {
            Request::CallTool { name, arguments } => {
                McpAppHost::call_tool(engine, obj, &app, name, arguments, done);
            }
            Request::ReadResource { uri } => {
                McpAppHost::mc_call(
                    engine,
                    obj,
                    &app,
                    "mcpApps.readResource",
                    json!({"uri": uri}),
                    done,
                );
            }
            Request::UpdateContext {
                content,
                structured,
            } => {
                let mut payload = json!({"content": content.unwrap_or(json!([]))});
                if let Some(structured) = structured {
                    payload["structuredContent"] = structured;
                }
                McpAppHost::mc_call(
                    engine,
                    obj,
                    &app,
                    "mcpApps.updateModelContext",
                    payload,
                    move |engine, result| done(engine, result.map(|_| json!({}))),
                );
            }
            Request::OpenLink { url } => {
                let opened = Bridge::of(engine).try_open_external(engine, &url);
                done(
                    engine,
                    if opened {
                        Ok(json!({}))
                    } else {
                        Err("The link could not be opened.".into())
                    },
                );
            }
            Request::DisplayMode { mode } => {
                let to_fullscreen = mode == "fullscreen";
                done(engine, Ok(json!({"mode": mode})));
                let cx = Cx::new(engine, obj);
                warn(
                    engine,
                    if to_fullscreen {
                        McpAppHost::emit_fullscreen_requested(&cx)
                    } else {
                        McpAppHost::emit_exit_requested(&cx)
                    },
                );
            }
            Request::Message { text: message } => {
                let thread = text(&app, "threadKey");
                let done = Rc::new(RefCell::new(Some(done)));
                let declined = done.clone();
                confirm(
                    engine,
                    &format!("Send this message from {server}?"),
                    &message.clone(),
                    "Send",
                    move |engine| {
                        let sent = controller::with::<Composer, _>(engine, |c, e| {
                            c.send_app_message(e, &thread, &message)
                        })
                        .unwrap_or(false);
                        if let Some(done) = done.borrow_mut().take() {
                            done(
                                engine,
                                if sent {
                                    Ok(json!({}))
                                } else {
                                    Err("The message could not be sent.".into())
                                },
                            );
                        }
                    },
                    move |engine| {
                        if let Some(done) = declined.borrow_mut().take() {
                            done(engine, Err(DECLINED.into()));
                        }
                    },
                );
            }
            Request::Download { files } => {
                let names = files
                    .iter()
                    .map(Download::name)
                    .collect::<Vec<_>>()
                    .join(", ");
                let done = Rc::new(RefCell::new(Some(done)));
                let declined = done.clone();
                confirm(
                    engine,
                    &format!("Save {names} from {server}?"),
                    "",
                    "Save",
                    move |engine| {
                        let result = save(engine, files.clone());
                        if let Some(done) = done.borrow_mut().take() {
                            done(engine, result.map(|()| json!({})));
                        }
                    },
                    move |engine| {
                        if let Some(done) = declined.borrow_mut().take() {
                            done(engine, Err(DECLINED.into()));
                        }
                    },
                );
            }
        }
    }

    /// A tool the app calls: refused when it is not the app's to call, run
    /// at once when it only reads, and otherwise once the user approves.
    fn call_tool(
        engine: &Engine,
        obj: ObjectId,
        app: &Json,
        name: String,
        arguments: Json,
        done: impl FnOnce(&Engine, Result<Json, String>) + 'static,
    ) {
        let app = app.clone();
        McpAppHost::mc_call(
            engine,
            obj,
            &app.clone(),
            "mcpApps.toolInfo",
            json!({"name": name}),
            move |engine, info| {
                let info = match info {
                    Ok(info) => info,
                    Err(message) => return done(engine, Err(message)),
                };
                if info.get("callable").and_then(Json::as_bool) != Some(true) {
                    return done(engine, Err("The app may not call this tool.".into()));
                }
                let server = text(&app, "server");
                let title = info
                    .get("title")
                    .and_then(Json::as_str)
                    .map(str::to_owned)
                    .unwrap_or_else(|| name.clone());
                let description = serde_json::to_string_pretty(&arguments).unwrap_or_default();
                let call = move |engine: &Engine, approved: bool, done: ToolDone| {
                    McpAppHost::mc_call(
                        engine,
                        obj,
                        &app,
                        "mcpApps.callTool",
                        json!({"name": name.clone(), "arguments": arguments.clone(), "approved": approved}),
                        done,
                    );
                };
                if info.get("readOnly").and_then(Json::as_bool) == Some(true) {
                    return call(engine, false, Box::new(done));
                }
                let done: Rc<RefCell<Option<ToolDone>>> =
                    Rc::new(RefCell::new(Some(Box::new(done))));
                let declined = done.clone();
                confirm(
                    engine,
                    &format!("Allow {server} to run {title}?"),
                    &description,
                    "Allow",
                    move |engine| {
                        if let Some(done) = done.borrow_mut().take() {
                            call(engine, true, done);
                        }
                    },
                    move |engine| {
                        if let Some(done) = declined.borrow_mut().take() {
                            done(engine, Err(DECLINED.into()));
                        }
                    },
                );
            },
        );
    }

    /// `method` for the app's tool call; an MC that says the session stopped
    /// also says so on the card.
    fn mc_call(
        engine: &Engine,
        obj: ObjectId,
        app: &Json,
        method: &str,
        payload: Json,
        done: impl FnOnce(&Engine, Result<Json, String>) + 'static,
    ) {
        let thread_key = text(app, "threadKey");
        let Some((environment, thread)) = thread_key.split_once(':') else {
            return done(engine, Err("The app's thread is not known.".into()));
        };
        let Some(mc) = controller::mc(engine) else {
            return done(engine, Err("Not connected.".into()));
        };
        let mut payload = payload;
        payload["threadId"] = json!(thread);
        payload["itemId"] = json!(text(app, "itemId"));
        mc.call(
            environment,
            method,
            payload,
            Box::new(move |engine, result: Result<Json, McError>| match result {
                Ok(value) => {
                    set(engine, obj, McpAppHost::NOTICE, Atom::new(""));
                    done(engine, Ok(value));
                }
                Err(error) => {
                    let detail = &error.detail;
                    let message = detail
                        .get("message")
                        .and_then(Json::as_str)
                        .map(str::to_owned)
                        .unwrap_or(error.message);
                    if detail.get("reason").and_then(Json::as_str) == Some("session-stopped") {
                        set(engine, obj, McpAppHost::NOTICE, Atom::new(&message));
                    }
                    done(engine, Err(message));
                }
            }),
        );
    }
}

fn confirm(
    engine: &Engine,
    title: &str,
    description: &str,
    label: &str,
    accepted: impl Fn(&Engine) + 'static,
    declined: impl Fn(&Engine) + 'static,
) {
    let answered = controller::with::<Menus, _>(engine, |menus, engine| {
        menus.confirm(
            engine,
            title,
            description,
            label,
            false,
            Some(Rc::new(accepted)),
            Some(Rc::new(declined)),
        );
    });
    if answered.is_none() {
        engine.log(
            ljos::prelude::LogLevel::Warning,
            "McpApp",
            String::from("no window to ask the user in"),
        );
    }
}

/// Saves what the app handed over: its files in the downloads folder, its
/// links opened in the browser.
fn save(engine: &Engine, files: Vec<Download>) -> Result<(), String> {
    let folder = SAVE_FOLDER.with(|f| f.borrow().clone()).unwrap_or_else(|| {
        ljos::prelude::Location::Download.writable(&ljos::prelude::PathEnv::from_process(), "", "")
    });
    let mut saved = Vec::new();
    for file in files {
        match file {
            Download::Embedded { name, bytes, .. } => {
                let path = crate::controllers::attachment_viewer::free_path(&folder, &name);
                std::fs::create_dir_all(&folder)
                    .and_then(|()| std::fs::write(&path, &bytes))
                    .map_err(|error| format!("Could not save {name}: {error}"))?;
                saved.push(path);
            }
            Download::Link { uri, .. } => {
                Bridge::of(engine).open_external(engine, &uri);
            }
        }
    }
    if let Some(path) = saved.first() {
        let title = if saved.len() == 1 {
            format!(
                "Saved {}",
                path.file_name()
                    .map(|n| n.to_string_lossy())
                    .unwrap_or_default()
            )
        } else {
            format!("Saved {} files", saved.len())
        };
        crate::controllers::attachment_viewer::toast(
            engine,
            "success",
            &title,
            &folder.to_string_lossy(),
        );
    }
    Ok(())
}

#[qml_impl]
impl McpAppHost {
    /// For the view: run `script` in the host page.
    #[qml(signal)]
    fn post_requested(script: Atom);

    /// The app may go full screen: the view opens its full-screen view.
    #[qml(signal)]
    fn fullscreen_requested();

    /// The full-screen view is done: the view closes it.
    #[qml(signal)]
    fn exit_requested();

    /// What the page logged (WebEngineView's javaScriptConsoleMessage):
    /// the relay's lines are the app's messages.
    #[qml(invokable)]
    fn console_message(cx: &Cx, _level: f64, message: Atom, _line: f64, _source: Atom) {
        let Some(inner) = inner_of(cx.engine, cx.this) else {
            return;
        };
        let nonce = inner.nonce.borrow().clone();
        if nonce.is_empty() {
            return;
        }
        let Some((data, active)) = relayed(&message, &nonce) else {
            return;
        };
        let context = context_of(cx.engine, cx.this);
        let effects = {
            let mut host = inner.host.borrow_mut();
            let generation = host.generation();
            host.receive(generation, &data, active, &context)
        };
        McpAppHost::run(cx.engine, cx.this, effects);
    }

    /// Opens a closed app again, as a new document.
    #[qml(invokable)]
    fn reopen(cx: &Cx) {
        set(cx.engine, cx.this, McpAppHost::CLOSED, false);
        McpAppHost::load(cx.engine, cx.this);
    }

    /// The user leaves full screen (its close button, Escape).
    #[qml(invokable)]
    fn exit(cx: &Cx) {
        warn(cx.engine, McpAppHost::emit_exit_requested(cx));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_this_loads_relay_is_heard() {
        let line = format!(
            "n1:{}",
            json!({"active": true, "message": "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":1}"})
        );
        assert_eq!(
            relayed(&line, "n1:"),
            Some((json!({"jsonrpc": "2.0", "method": "ping", "id": 1}), true))
        );
        assert_eq!(relayed(&line, "n2:"), None);
    }

    #[test]
    fn a_card_is_as_tall_as_its_content_within_bounds() {
        assert_eq!(card_height(150.4), 150.0);
        assert_eq!(card_height(10.0), MIN_HEIGHT);
        assert_eq!(card_height(5000.0), MAX_HEIGHT);
        assert_eq!(card_height(f64::NAN), MIN_HEIGHT);
    }

    #[test]
    fn the_page_cannot_be_broken_out_of() {
        let page = host_page("https://mc/a?x=\"><script>", "</script>");
        assert!(!page.contains("\"><script>"));
        assert!(!page.contains("\"</script>\""));
    }
}
