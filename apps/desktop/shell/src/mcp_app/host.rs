//! The host side of the MCP Apps bridge (spec 2026-01-26, plus the draft's
//! `ui/download-file` and `ui/notifications/request-teardown`): JSON-RPC 2.0
//! between the desktop and one app document, with no view or MC in it.
//! Ported from upstream's `packages/client-runtime/src/mcpApps/host.ts`.
//!
//! The view hands each message the app posted to [`Host::receive`], tagged
//! with the generation of the document that posted it; what the app asked
//! of the shell comes back as [`Effect::Ask`], answered with
//! [`Host::answer`]. A reload starts a new generation: anything the
//! documents before it still send, or answers to what they asked, is
//! dropped, so a late teardown cannot close the app that replaced it.

use std::collections::HashSet;

use serde_json::{Map, Value as Json, json};

pub const PROTOCOL_VERSION: &str = "2026-01-26";
/// The largest message an app may post, as JSON.
pub const MAX_MESSAGE_BYTES: usize = 256 * 1024;
/// Requests an app may have in flight at once; more are refused, not queued.
pub const MAX_PENDING: usize = 16;
const MAX_DOWNLOAD_NAME: usize = 200;

/// What the app asked the shell for: answered with [`Host::answer`].
#[derive(Clone, Debug, PartialEq)]
pub enum Request {
    CallTool {
        name: String,
        arguments: Json,
    },
    ReadResource {
        uri: String,
    },
    OpenLink {
        url: String,
    },
    Message {
        text: String,
    },
    UpdateContext {
        content: Option<Json>,
        structured: Option<Json>,
    },
    /// A mode the host and the app both offer, other than the current one;
    /// full screen only with the user's tap behind it.
    DisplayMode {
        mode: String,
    },
    Download {
        files: Vec<Download>,
    },
}

/// A file an app asked to save: embedded bytes, or a link on its server.
#[derive(Clone, Debug, PartialEq)]
pub enum Download {
    Embedded {
        name: String,
        mime_type: String,
        bytes: Vec<u8>,
    },
    Link {
        name: String,
        uri: String,
    },
}

impl Download {
    pub fn name(&self) -> &str {
        match self {
            Download::Embedded { name, .. } | Download::Link { name, .. } => name,
        }
    }
}

/// What the view does for the host.
#[derive(Clone, Debug, PartialEq)]
pub enum Effect {
    /// Posts a JSON-RPC message to the app document.
    Post(Json),
    /// The app asked for `request` under JSON-RPC id `id`.
    Ask { id: Json, request: Request },
    /// The app's content is this tall.
    Resize { height: f64 },
    /// The app asked to be closed.
    Teardown,
}

/// One app document's side of the bridge.
#[derive(Clone, Debug, Default)]
pub struct Host {
    generation: u64,
    initialized: bool,
    /// The tool call's arguments and result, once known.
    tool_call: Option<(Json, Option<Json>)>,
    tool_call_sent: bool,
    /// The ids of the app's requests the shell has not answered.
    pending: HashSet<String>,
    /// The host context the app last saw.
    sent_context: Option<Map<String, Json>>,
    /// The modes the app declared at initialize; None when it declared none.
    app_modes: Option<Vec<String>>,
}

fn id_key(id: &Json) -> String {
    id.to_string()
}

fn is_id(id: &Json) -> bool {
    id.is_string() || id.as_f64().is_some_and(f64::is_finite)
}

fn respond(id: &Json, result: Json) -> Effect {
    Effect::Post(json!({"jsonrpc": "2.0", "id": id, "result": result}))
}

fn fail(id: &Json, code: i64, message: &str) -> Effect {
    Effect::Post(json!({"jsonrpc": "2.0", "id": id,
                        "error": {"code": code, "message": message}}))
}

fn notify(method: &str, params: Json) -> Effect {
    Effect::Post(json!({"jsonrpc": "2.0", "method": method, "params": params}))
}

/// A `CallToolResult` as the spec's schema takes it: providers report an
/// absent field as null (Codex sends `_meta: null`), which the SDK rejects,
/// dropping the whole message.
pub fn tool_result(result: &Json) -> Json {
    let mut out = Map::new();
    out.insert(
        "content".into(),
        match result.get("content") {
            Some(content @ Json::Array(_)) => content.clone(),
            _ => json!([]),
        },
    );
    if let Some(structured @ Json::Object(_)) = result.get("structuredContent") {
        out.insert("structuredContent".into(), structured.clone());
    }
    if result.get("isError") == Some(&Json::Bool(true)) {
        out.insert("isError".into(), Json::Bool(true));
    }
    if let Some(meta @ Json::Object(_)) = result.get("_meta") {
        out.insert("_meta".into(), meta.clone());
    }
    Json::Object(out)
}

/// The name a download is saved under: the app's, else the last part of
/// its URI before any query or fragment, made safe for a file system.
pub fn download_name(uri: Option<&str>, name: Option<&str>) -> String {
    let raw = match (name, uri) {
        (Some(name), _) if !name.trim().is_empty() => name.to_owned(),
        (_, Some(uri)) => uri
            .split(['?', '#'])
            .next()
            .unwrap_or_default()
            .split('/')
            .rfind(|part| !part.is_empty())
            .unwrap_or("download")
            .to_owned(),
        _ => "download".to_owned(),
    };
    let safe: String = raw
        .chars()
        .map(|c| {
            if "\\/:*?\"<>|".contains(c) || (c as u32) < 32 {
                '-'
            } else {
                c
            }
        })
        .take(MAX_DOWNLOAD_NAME)
        .collect();
    if safe.is_empty() {
        "download".to_owned()
    } else {
        safe
    }
}

/// The bytes of an MCP resource's contents: `text` as UTF-8, `blob` from
/// base64.
fn resource_bytes(content: &Json) -> Option<Vec<u8>> {
    if let Some(text) = content.get("text").and_then(Json::as_str) {
        return Some(text.as_bytes().to_vec());
    }
    let blob = content.get("blob")?.as_str()?;
    use base64::Engine as _;
    base64::engine::general_purpose::STANDARD.decode(blob).ok()
}

/// `ui/download-file` contents: embedded resources and resource links.
pub fn downloads(contents: &Json) -> Option<Vec<Download>> {
    let entries = contents.as_array().filter(|e| !e.is_empty())?;
    entries
        .iter()
        .map(|entry| {
            let str_of = |v: &Json, key: &str| v.get(key).and_then(Json::as_str).map(str::to_owned);
            match entry.get("type").and_then(Json::as_str) {
                Some("resource") => {
                    let resource = entry.get("resource").filter(|r| r.is_object())?;
                    let bytes = resource_bytes(resource)?;
                    Some(Download::Embedded {
                        name: download_name(
                            str_of(resource, "uri").as_deref(),
                            str_of(resource, "name").as_deref(),
                        ),
                        mime_type: str_of(resource, "mimeType")
                            .unwrap_or_else(|| "application/octet-stream".into()),
                        bytes,
                    })
                }
                Some("resource_link") => {
                    let uri = str_of(entry, "uri")?;
                    Some(Download::Link {
                        name: download_name(Some(&uri), str_of(entry, "name").as_deref()),
                        uri,
                    })
                }
                _ => None,
            }
        })
        .collect()
}

impl Host {
    pub fn new() -> Host {
        Host::default()
    }

    /// The generation of the document showing now.
    pub fn generation(&self) -> u64 {
        self.generation
    }

    pub fn initialized(&self) -> bool {
        self.initialized
    }

    pub fn pending(&self) -> usize {
        self.pending.len()
    }

    /// A new document replaces the one showing: what the old one sends, and
    /// the answers to what it asked, are dropped from now on.
    pub fn reload(&mut self) -> u64 {
        let tool_call = self.tool_call.take();
        *self = Host {
            generation: self.generation + 1,
            tool_call,
            ..Host::default()
        };
        self.generation
    }

    /// The original tool call's arguments and result: they reach the app
    /// once it has initialized, and once only.
    pub fn set_tool_call(&mut self, arguments: Json, result: Option<Json>) -> Vec<Effect> {
        if self.tool_call.is_none() {
            self.tool_call = Some((arguments, result));
        }
        self.send_tool_call()
    }

    fn send_tool_call(&mut self) -> Vec<Effect> {
        if !self.initialized || self.tool_call_sent {
            return Vec::new();
        }
        let Some((arguments, result)) = &self.tool_call else {
            return Vec::new();
        };
        self.tool_call_sent = true;
        let arguments = if arguments.is_object() {
            arguments.clone()
        } else {
            json!({})
        };
        let mut out = vec![notify(
            "ui/notifications/tool-input",
            json!({"arguments": arguments}),
        )];
        if let Some(result) = result {
            out.push(notify("ui/notifications/tool-result", tool_result(result)));
        }
        out
    }

    /// What changed in `context` since the app last saw it, as
    /// `host-context-changed`; nothing before the app initialized.
    pub fn context_changed(&mut self, context: &Map<String, Json>) -> Vec<Effect> {
        let Some(sent) = &self.sent_context else {
            return Vec::new();
        };
        if !self.initialized {
            return Vec::new();
        }
        let changes: Map<String, Json> = context
            .iter()
            .filter(|(key, value)| sent.get(*key) != Some(value))
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect();
        self.sent_context = Some(context.clone());
        if changes.is_empty() {
            Vec::new()
        } else {
            vec![notify(
                "ui/notifications/host-context-changed",
                Json::Object(changes),
            )]
        }
    }

    /// The shell's answer to the app's request `id`, asked by the document of
    /// `generation`: dropped when that document has been replaced.
    pub fn answer(
        &mut self,
        generation: u64,
        id: &Json,
        result: Result<Json, String>,
    ) -> Vec<Effect> {
        if generation != self.generation || !self.pending.remove(&id_key(id)) {
            return Vec::new();
        }
        vec![match result {
            Ok(result) => respond(id, result),
            Err(message) => fail(
                id,
                -32000,
                if message.trim().is_empty() {
                    "Request failed."
                } else {
                    &message
                },
            ),
        }]
    }

    /// One message the document of `generation` posted. `active` says the
    /// user's tap inside the app is behind it; `context` is the host context
    /// now.
    pub fn receive(
        &mut self,
        generation: u64,
        data: &Json,
        active: bool,
        context: &Map<String, Json>,
    ) -> Vec<Effect> {
        if generation != self.generation || data.get("jsonrpc") != Some(&json!("2.0")) {
            return Vec::new();
        }
        let id = data.get("id").filter(|id| is_id(id)).cloned();
        let method = data.get("method").and_then(Json::as_str);
        if serde_json::to_vec(data).map_or(usize::MAX, |b| b.len()) > MAX_MESSAGE_BYTES {
            return match (id, method) {
                (Some(id), Some(_)) => vec![fail(&id, -32600, "Message too large.")],
                _ => Vec::new(),
            };
        }
        let Some(method) = method else {
            // A response to something the host asked: nothing waits on one.
            return Vec::new();
        };
        let empty = Map::new();
        let params = data
            .get("params")
            .and_then(Json::as_object)
            .unwrap_or(&empty);
        match id {
            Some(id) => self.request(&id, method, params, active, context),
            None => self.notification(method, params, context),
        }
    }

    fn ask(&mut self, id: &Json, request: Request) -> Vec<Effect> {
        if self.pending.len() >= MAX_PENDING {
            return vec![fail(id, -32000, "Too many requests in flight.")];
        }
        if !self.pending.insert(id_key(id)) {
            return vec![fail(id, -32600, "A request with this id is in flight.")];
        }
        vec![Effect::Ask {
            id: id.clone(),
            request,
        }]
    }

    fn request(
        &mut self,
        id: &Json,
        method: &str,
        params: &Map<String, Json>,
        active: bool,
        context: &Map<String, Json>,
    ) -> Vec<Effect> {
        let text = |key: &str| params.get(key).and_then(Json::as_str);
        match method {
            "ui/initialize" => {
                self.app_modes = params
                    .get("appCapabilities")
                    .and_then(|c| c.get("availableDisplayModes"))
                    .and_then(Json::as_array)
                    .map(|modes| {
                        modes
                            .iter()
                            .filter_map(|m| m.as_str().map(str::to_owned))
                            .collect()
                    });
                self.sent_context = Some(context.clone());
                vec![respond(
                    id,
                    json!({
                        "protocolVersion": PROTOCOL_VERSION,
                        "hostInfo": {"name": "hal-c2", "version": env!("CARGO_PKG_VERSION")},
                        "hostCapabilities": {
                            "openLinks": {}, "serverTools": {}, "serverResources": {},
                            "logging": {}, "message": {"text": {}},
                            "updateModelContext": {"text": {}, "structuredContent": {}},
                            "downloadFile": {}, "sandbox": {},
                        },
                        "hostContext": context,
                    }),
                )]
            }
            "ping" => vec![respond(id, json!({}))],
            "tools/call" => {
                let arguments = params.get("arguments").cloned().unwrap_or(json!({}));
                match text("name") {
                    Some(name) if !name.trim().is_empty() && arguments.is_object() => self.ask(
                        id,
                        Request::CallTool {
                            name: name.to_owned(),
                            arguments,
                        },
                    ),
                    _ => vec![fail(
                        id,
                        -32602,
                        "tools/call needs a tool name and object arguments.",
                    )],
                }
            }
            "resources/read" => match text("uri") {
                Some(uri) if !uri.trim().is_empty() => self.ask(
                    id,
                    Request::ReadResource {
                        uri: uri.to_owned(),
                    },
                ),
                _ => vec![fail(id, -32602, "resources/read needs a uri.")],
            },
            "ui/open-link" => match text("url") {
                Some(url)
                    if url
                        .get(..7)
                        .is_some_and(|s| s.eq_ignore_ascii_case("http://"))
                        || url
                            .get(..8)
                            .is_some_and(|s| s.eq_ignore_ascii_case("https://")) =>
                {
                    self.ask(
                        id,
                        Request::OpenLink {
                            url: url.to_owned(),
                        },
                    )
                }
                _ => vec![fail(id, -32602, "Only http(s) links can be opened.")],
            },
            "ui/message" => {
                // The SDK sends a list of blocks; the spec text shows one.
                let blocks = match params.get("content") {
                    Some(Json::Array(blocks)) => blocks.clone(),
                    Some(block) => vec![block.clone()],
                    None => Vec::new(),
                };
                let texts: Option<Vec<&str>> = blocks
                    .iter()
                    .map(|b| {
                        (b.get("type") == Some(&json!("text")))
                            .then(|| b.get("text").and_then(Json::as_str))
                            .flatten()
                    })
                    .collect();
                match texts {
                    Some(texts) if text("role") == Some("user") && !texts.is_empty() => {
                        let text = texts.join("\n").trim().to_owned();
                        if text.is_empty() {
                            vec![fail(id, -32602, "ui/message needs non-empty text.")]
                        } else {
                            self.ask(id, Request::Message { text })
                        }
                    }
                    _ => vec![fail(
                        id,
                        -32602,
                        "Only text messages from the user role are supported.",
                    )],
                }
            }
            "ui/request-display-mode" => {
                let current = context
                    .get("displayMode")
                    .and_then(Json::as_str)
                    .unwrap_or("inline")
                    .to_owned();
                let offered = |mode: &str| {
                    context
                        .get("availableDisplayModes")
                        .and_then(Json::as_array)
                        .is_some_and(|modes| modes.iter().any(|m| m == mode))
                };
                // A mode the host lacks or the app did not declare leaves the
                // current one, and so does full screen with no tap of the
                // user's in the app behind it.
                let allowed = text("mode").filter(|mode| {
                    offered(mode)
                        && self
                            .app_modes
                            .as_ref()
                            .is_none_or(|modes| modes.iter().any(|m| m == mode))
                        && (*mode != "fullscreen" || active)
                        && *mode != current
                });
                match allowed {
                    Some(mode) => self.ask(
                        id,
                        Request::DisplayMode {
                            mode: mode.to_owned(),
                        },
                    ),
                    None => vec![respond(id, json!({"mode": current}))],
                }
            }
            "ui/update-model-context" => {
                let content = params.get("content").cloned();
                let structured = params.get("structuredContent").cloned();
                if content.as_ref().is_some_and(|c| !c.is_array())
                    || structured.as_ref().is_some_and(|s| !s.is_object())
                {
                    return vec![fail(
                        id,
                        -32602,
                        "Model context needs content blocks or an object of structured content.",
                    )];
                }
                self.ask(
                    id,
                    Request::UpdateContext {
                        content,
                        structured,
                    },
                )
            }
            "ui/download-file" => match params.get("contents").and_then(downloads) {
                Some(files) => self.ask(id, Request::Download { files }),
                None => vec![fail(
                    id,
                    -32602,
                    "ui/download-file needs embedded resources or resource links.",
                )],
            },
            _ => vec![fail(id, -32601, &format!("Method not found: {method}"))],
        }
    }

    fn notification(
        &mut self,
        method: &str,
        params: &Map<String, Json>,
        context: &Map<String, Json>,
    ) -> Vec<Effect> {
        match method {
            "ui/notifications/initialized" => {
                if self.initialized {
                    return Vec::new();
                }
                self.initialized = true;
                let mut out = self.send_tool_call();
                // The theme or size may have changed since initialize.
                out.extend(self.context_changed(context));
                out
            }
            "ui/notifications/size-changed" => params
                .get("height")
                .and_then(Json::as_f64)
                .filter(|h| h.is_finite())
                .map(|height| vec![Effect::Resize { height }])
                .unwrap_or_default(),
            "ui/notifications/request-teardown" => vec![Effect::Teardown],
            _ => Vec::new(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_download_is_named_before_its_query_or_fragment() {
        let uri = Some("https://example.invalid/report.csv?version=2");
        assert_eq!(download_name(uri, None), "report.csv");
        assert_eq!(
            download_name(Some("https://example.invalid/a/report.csv#top"), None),
            "report.csv"
        );
        assert_eq!(
            download_name(Some("https://example.invalid/?x=1"), None),
            "example.invalid"
        );
        assert_eq!(download_name(None, Some("a/b:c")), "a-b-c");
        assert_eq!(download_name(None, None), "download");
    }

    #[test]
    fn full_screen_needs_a_tap() {
        let mut host = Host::new();
        let context = json!({"displayMode": "inline",
                             "availableDisplayModes": ["inline", "fullscreen"]});
        let context = context.as_object().unwrap();
        let ask = json!({"jsonrpc": "2.0", "id": 1, "method": "ui/request-display-mode",
                         "params": {"mode": "fullscreen"}});
        assert_eq!(
            host.receive(0, &ask, false, context),
            vec![respond(&json!(1), json!({"mode": "inline"}))]
        );
        assert!(matches!(
            host.receive(0, &ask, true, context).as_slice(),
            [Effect::Ask {
                request: Request::DisplayMode { .. },
                ..
            }]
        ));
    }

    #[test]
    fn a_replaced_document_is_not_heard() {
        let mut host = Host::new();
        let old = host.generation();
        host.reload();
        let teardown = json!({"jsonrpc": "2.0", "method": "ui/notifications/request-teardown"});
        assert!(host.receive(old, &teardown, false, &Map::new()).is_empty());
        assert_eq!(
            host.receive(host.generation(), &teardown, false, &Map::new()),
            vec![Effect::Teardown]
        );
    }
}
