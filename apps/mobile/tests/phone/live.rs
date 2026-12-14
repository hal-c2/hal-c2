//! An MC the phone really talks to, as mobile-qt's PairableMc was: a
//! server on loopback that gives out the descriptor, spends a pairing token
//! on a session (`/oauth/token`), gives a socket ticket to a session it
//! has not revoked, and on the socket says hello, answers the shell's
//! subscription with its one thread, and answers calls. Everything it saw
//! is kept for the test to read; a test waits by delivering the phone's
//! events until what it looks at holds (`Phone::until`), never by sleeping.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::mpsc::{UnboundedSender, unbounded_channel};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::handshake::server::{ErrorResponse, Request, Response};
use tokio_tungstenite::tungstenite::http::StatusCode;
use tokio_tungstenite::tungstenite::protocol::CloseFrame;
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;

/// The protocol the phone speaks (hal_c2_mc::PROTOCOL).
pub const PROTOCOL: i64 = 3;

enum Control {
    Close(u16, String),
    Drop,
}

struct Socket {
    session: String,
    control: UnboundedSender<Control>,
}

struct State {
    name: String,
    label: String,
    protocol: i64,
    /// The tokens a link may carry, until one is spent.
    unspent: Vec<String>,
    /// The links given out, to name each token once.
    links: usize,
    /// The sessions the exchange bought, in order, and whether each is
    /// still good.
    sessions: Vec<(String, bool)>,
    /// The forms the exchange was sent, in order.
    exchanges: Vec<String>,
    /// Ticket to the session it was given for.
    tickets: Vec<(String, String)>,
    sockets: HashMap<u64, Socket>,
    /// How many sockets were opened over the MC's life.
    opened: usize,
    /// Every `sub` frame the shell sent.
    subs: Vec<Value>,
    /// The (socket, subscription) pairs let go of.
    unsubbed: Vec<(u64, i64)>,
    /// Every call, as (environment, method).
    calls: Vec<(String, String)>,
}

struct Shared {
    state: Mutex<State>,
    next_socket: AtomicU64,
}

/// An MC at `origin`, serving environment `env-<name>`.
#[derive(Clone)]
pub struct LiveMc {
    pub origin: String,
    shared: Arc<Shared>,
}

impl LiveMc {
    pub fn start(name: &str, label: &str) -> LiveMc {
        let std_listener = std::net::TcpListener::bind("127.0.0.1:0").expect("a port");
        std_listener.set_nonblocking(true).expect("nonblocking");
        let port = std_listener.local_addr().expect("its port").port();
        let shared = Arc::new(Shared {
            state: Mutex::new(State {
                name: name.to_owned(),
                label: label.to_owned(),
                protocol: PROTOCOL,
                unspent: Vec::new(),
                links: 0,
                sessions: Vec::new(),
                exchanges: Vec::new(),
                tickets: Vec::new(),
                sockets: HashMap::new(),
                opened: 0,
                subs: Vec::new(),
                unsubbed: Vec::new(),
                calls: Vec::new(),
            }),
            next_socket: AtomicU64::new(1),
        });
        let serving = shared.clone();
        std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .expect("a runtime");
            runtime.block_on(async move {
                let listener = TcpListener::from_std(std_listener).expect("a listener");
                loop {
                    let Ok((stream, _)) = listener.accept().await else {
                        return;
                    };
                    tokio::spawn(serve(stream, serving.clone()));
                }
            });
        });
        LiveMc {
            origin: format!("http://127.0.0.1:{port}"),
            shared,
        }
    }

    fn state(&self) -> std::sync::MutexGuard<'_, State> {
        self.shared.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn environment(&self) -> String {
        format!("env-{}", self.state().name)
    }

    pub fn thread_title(&self) -> String {
        format!("thread of {}", self.state().name)
    }

    /// A link the user pastes: spendable once.
    pub fn link(&self) -> String {
        let mut state = self.state();
        state.links += 1;
        let token = format!("pair-{}-{}", state.name, state.links);
        state.unspent.push(token.clone());
        format!("{}/pair#token={token}", self.origin)
    }

    pub fn set_label(&self, label: &str) {
        self.state().label = label.to_owned();
    }

    /// The protocol its descriptor names.
    pub fn set_protocol(&self, protocol: i64) {
        self.state().protocol = protocol;
    }

    /// The forms the exchange was sent, in order.
    pub fn exchanges(&self) -> Vec<String> {
        self.state().exchanges.clone()
    }

    /// The sessions it bought, in order.
    pub fn sessions(&self) -> Vec<String> {
        self.state().sessions.iter().map(|s| s.0.clone()).collect()
    }

    pub fn last_session(&self) -> String {
        self.sessions().pop().unwrap_or_default()
    }

    /// How many sockets are open now.
    pub fn sockets(&self) -> usize {
        self.state().sockets.len()
    }

    /// How many sockets were opened over the MC's life; every one needed
    /// a ticket.
    pub fn opened(&self) -> usize {
        self.state().opened
    }

    /// How many socket tickets it gave out.
    pub fn tickets(&self) -> usize {
        self.state().tickets.len()
    }

    /// The `sub` frames of one shape type, in order.
    pub fn subs(&self, kind: &str) -> Vec<Value> {
        self.state()
            .subs
            .iter()
            .filter(|frame| frame["shape"]["type"] == kind)
            .cloned()
            .collect()
    }

    /// Every shape asked for, in order.
    pub fn shapes(&self) -> Vec<Value> {
        self.state()
            .subs
            .iter()
            .map(|f| f["shape"].clone())
            .collect()
    }

    /// The shapes followed now: on a socket still open, and not let go of.
    pub fn following(&self) -> Vec<Value> {
        let state = self.state();
        state
            .subs
            .iter()
            .filter(|f| {
                let socket = f["socket"].as_u64().unwrap_or(0);
                state.sockets.contains_key(&socket)
                    && !state
                        .unsubbed
                        .contains(&(socket, f["id"].as_i64().unwrap_or(-1)))
            })
            .map(|f| f["shape"].clone())
            .collect()
    }

    /// The environments `method` was called for, in order.
    pub fn calls(&self, method: &str) -> Vec<String> {
        self.state()
            .calls
            .iter()
            .filter(|(_, m)| m == method)
            .map(|(environment, _)| environment.clone())
            .collect()
    }

    /// The session is no longer good: its sockets are closed as a revoked
    /// session's are, and it is given no ticket.
    pub fn revoke(&self, session: &str) {
        let mut state = self.state();
        for known in state.sessions.iter_mut().filter(|s| s.0 == session) {
            known.1 = false;
        }
        for socket in state.sockets.values().filter(|s| s.session == session) {
            let _ = socket
                .control
                .send(Control::Close(4401, "session revoked".into()));
        }
    }

    /// Drops every socket without a word, as a lost network does.
    pub fn drop_sockets(&self) {
        for socket in self.state().sockets.values() {
            let _ = socket.control.send(Control::Drop);
        }
    }
}

async fn serve(mut stream: TcpStream, shared: Arc<Shared>) {
    let Some(head) = peek_head(&stream).await else {
        return;
    };
    let path = head
        .split_whitespace()
        .nth(1)
        .unwrap_or_default()
        .to_owned();
    if path.starts_with("/ws") {
        socket(stream, shared).await;
        return;
    }
    let request = read_request(&mut stream).await;
    let (status, body) = answer(&path, &request, &shared);
    let response = format!(
        "HTTP/1.1 {status} X\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    let _ = stream.write_all(response.as_bytes()).await;
    let _ = stream.shutdown().await;
}

async fn peek_head(stream: &TcpStream) -> Option<String> {
    let mut buffer = [0u8; 1024];
    loop {
        let n = stream.peek(&mut buffer).await.ok()?;
        if n == 0 {
            return None;
        }
        let text = String::from_utf8_lossy(&buffer[..n]);
        if let Some(line) = text.split("\r\n").next().filter(|_| text.contains("\r\n")) {
            return Some(line.to_owned());
        }
        // A request line that fills the buffer without ending never will
        // within it: peeking again returns the same bytes, so give up.
        if n == buffer.len() {
            return None;
        }
        stream.readable().await.ok()?;
    }
}

async fn read_request(stream: &mut TcpStream) -> String {
    let mut bytes = Vec::new();
    let mut buffer = [0u8; 4096];
    loop {
        let n = stream.read(&mut buffer).await.unwrap_or(0);
        if n == 0 {
            break;
        }
        bytes.extend_from_slice(&buffer[..n]);
        let text = String::from_utf8_lossy(&bytes);
        if let Some(end) = text.find("\r\n\r\n") {
            let length = text[..end]
                .lines()
                .find_map(|line| {
                    let (name, value) = line.split_once(':')?;
                    name.eq_ignore_ascii_case("content-length")
                        .then(|| value.trim().parse().ok())?
                })
                .unwrap_or(0usize);
            if bytes.len() >= end + 4 + length {
                break;
            }
        }
    }
    String::from_utf8_lossy(&bytes).into_owned()
}

fn header(request: &str, name: &str) -> String {
    request
        .lines()
        .find_map(|line| {
            let (key, value) = line.split_once(':')?;
            key.eq_ignore_ascii_case(name)
                .then(|| value.trim().to_owned())
        })
        .unwrap_or_default()
}

fn answer(path: &str, request: &str, shared: &Shared) -> (u16, String) {
    let mut state = shared.state.lock().unwrap_or_else(|e| e.into_inner());
    match path {
        "/.well-known/hal-c2/environment" => (
            200,
            json!({
                "environmentId": format!("env-{}", state.name),
                "label": state.label,
                "orchestrationProtocolVersion": state.protocol,
            })
            .to_string(),
        ),
        "/oauth/token" => {
            let form = request
                .split_once("\r\n\r\n")
                .map(|(_, body)| body.to_owned())
                .unwrap_or_default();
            state.exchanges.push(form.clone());
            let offered = form
                .split('&')
                .find_map(|pair| pair.strip_prefix("subject_token="))
                .unwrap_or_default()
                .to_owned();
            let Some(at) = state.unspent.iter().position(|t| *t == offered) else {
                return (400, json!({"error": "invalid_grant"}).to_string());
            };
            state.unspent.remove(at);
            let session = format!("session-{}-{}", state.name, state.sessions.len() + 1);
            state.sessions.push((session.clone(), true));
            (
                200,
                json!({"access_token": session, "token_type": "Bearer", "expires_in": 3600})
                    .to_string(),
            )
        }
        "/api/auth/websocket-ticket" => {
            let bearer = header(request, "authorization");
            let good = state
                .sessions
                .iter()
                .any(|(session, good)| *good && bearer == format!("Bearer {session}"));
            if !good {
                return (401, json!({"error": "unauthorized"}).to_string());
            }
            let session = bearer.trim_start_matches("Bearer ").to_owned();
            let ticket = format!("tk-{}-{}", state.name, state.tickets.len() + 1);
            state.tickets.push((ticket.clone(), session));
            (
                200,
                json!({"ticket": ticket, "expiresAt": "2099-01-01T00:00:00Z"}).to_string(),
            )
        }
        // The credential's own scopes, asked for by the bearer.
        "/api/auth/session" => (
            200,
            json!({"authenticated": true, "scopes": ["orchestration:read"]}).to_string(),
        ),
        _ => (404, "{}".to_owned()),
    }
}

// tungstenite's handshake callback returns its refusal unboxed.
#[allow(clippy::result_large_err)]
async fn socket(stream: TcpStream, shared: Arc<Shared>) {
    let mut session = String::new();
    let accepting = |request: &Request, response: Response| -> Result<Response, ErrorResponse> {
        let query = request.uri().query().unwrap_or_default().to_owned();
        let refuse = |status: StatusCode, why: &str| {
            let mut refusal = ErrorResponse::new(Some(why.to_owned()));
            *refusal.status_mut() = status;
            Err(refusal)
        };
        let Some(credential) = query.strip_suffix(&format!("&protocol={PROTOCOL}")) else {
            return refuse(StatusCode::UPGRADE_REQUIRED, "protocol_incompatible");
        };
        let state = shared.state.lock().unwrap_or_else(|e| e.into_inner());
        // A session's token does not open a socket: it buys a ticket.
        let owner = credential
            .strip_prefix("wsTicket=")
            .and_then(|ticket| state.tickets.iter().find(|(t, _)| t == ticket))
            .map(|(_, owner)| owner.clone());
        match owner {
            Some(owner) if state.sessions.iter().any(|(s, good)| *s == owner && *good) => {
                session = owner;
                Ok(response)
            }
            _ => refuse(StatusCode::UNAUTHORIZED, "unauthorized"),
        }
    };
    let Ok(mut ws) = tokio_tungstenite::accept_hdr_async(stream, accepting).await else {
        return;
    };
    let id = shared.next_socket.fetch_add(1, Ordering::SeqCst);
    let (control, mut controls) = unbounded_channel();
    let name = {
        let mut state = shared.state.lock().unwrap_or_else(|e| e.into_inner());
        state.opened += 1;
        state.sockets.insert(id, Socket { session, control });
        state.name.clone()
    };
    let hello = json!({"t": "hello", "protocol": PROTOCOL, "mc": format!("mc-{name}"), "environment": format!("env-{name}")});
    let _ = ws.send(Message::text(hello.to_string())).await;
    loop {
        tokio::select! {
            message = ws.next() => match message {
                Some(Ok(Message::Text(text))) => {
                    let Ok(frame) = serde_json::from_str::<Value>(text.as_str()) else { continue };
                    for reply in react(&shared, id, frame) {
                        let _ = ws.send(Message::text(reply.to_string())).await;
                    }
                }
                Some(Ok(_)) => {}
                Some(Err(_)) | None => break,
            },
            control = controls.recv() => match control {
                Some(Control::Close(code, reason)) => {
                    let frame = CloseFrame { code: CloseCode::from(code), reason: reason.into() };
                    let _ = ws.close(Some(frame)).await;
                }
                Some(Control::Drop) | None => break,
            },
        }
    }
    shared
        .state
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .sockets
        .remove(&id);
}

/// What the MC says to one frame the shell sent.
fn react(shared: &Shared, socket: u64, frame: Value) -> Vec<Value> {
    let mut state = shared.state.lock().unwrap_or_else(|e| e.into_inner());
    let id = frame["id"].clone();
    match frame["t"].as_str().unwrap_or_default() {
        "ping" => vec![json!({"t": "pong"})],
        "unsub" => {
            state.unsubbed.push((socket, id.as_i64().unwrap_or(-1)));
            Vec::new()
        }
        "sub" => {
            let mut told = frame.clone();
            told["socket"] = json!(socket);
            state.subs.push(told);
            if frame["shape"]["type"] != "shell" {
                return Vec::new();
            }
            let mc = format!("mc-{}", state.name);
            let environment = format!("env-{}", state.name);
            let thread = format!("t-env-{}", state.name);
            vec![json!({
                "t": "shell",
                "id": id,
                "mcs": [{
                    "mc": mc,
                    "online": true,
                    "environment": {"environmentId": environment, "label": state.label},
                }],
                "rows": [[mc, thread, "thread", {"id": thread, "title": format!("thread of {}", state.name)}]],
            })]
        }
        "rpc" => {
            state.calls.push((
                frame["environment"].as_str().unwrap_or_default().to_owned(),
                frame["method"].as_str().unwrap_or_default().to_owned(),
            ));
            vec![json!({"t": "rpc.result", "id": id, "result": null})]
        }
        _ => Vec::new(),
    }
}
