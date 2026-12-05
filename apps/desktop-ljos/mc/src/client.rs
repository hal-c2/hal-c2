//! The owner's side of a connection, on the thread that runs the UI.

use std::cell::RefCell;
use std::collections::{BTreeMap, HashMap};
use std::rc::{Rc, Weak};
use std::time::Duration;

use chrono::{DateTime, Utc};
use serde_json::{Map, Value};
use url::Url;

use crate::{CallError, Frame, McEvent, McHandle, Phase, Status};

pub type SubId = u64;
pub type ListenerId = u64;

type StatusListener = Box<dyn FnMut(&Status)>;
type CheckedListener = Box<dyn FnMut(bool)>;
type RenewedListener = Box<dyn FnMut(DateTime<Utc>)>;
type FrameHandler = Box<dyn FnMut(&Frame)>;
type Resume = Box<dyn FnMut() -> Frame>;
type Reply = Box<dyn FnOnce(Result<Value, CallError>)>;
type BytesReply = Box<dyn FnOnce(Result<Vec<u8>, CallError>)>;
type Renewed = Box<dyn FnOnce(Result<(), CallError>)>;

/// How long before its credential runs out an HTTP request renews it.
pub const DEFAULT_RENEW_WITHIN: chrono::TimeDelta = chrono::TimeDelta::hours(24);

/// The shell's connection to its MC, as its controllers use it: subscriptions
/// multiplexed by id, sent once the MC says hello and again after every
/// reconnect or `resync`, from where their owner says they had got to
/// (`resume`), or whole; calls with replies.
///
/// It lives on one thread (the UI's) and holds every callback; the I/O runs
/// behind its [`McHandle`]. Feed it every [`McEvent`] the handle's sink got,
/// in order, with [`McClient::deliver`]. Callbacks run inside `deliver`, never
/// inside the call that registered them, and may call back into the client.
///
/// Cloning is cheap and shares the connection. Callbacks that keep the
/// client should hold a [`WeakMcClient`]: a callback holding a clone keeps
/// itself alive. Once the last clone goes the connection closes and no
/// callback runs again.
#[derive(Clone)]
pub struct McClient {
    inner: Rc<Inner>,
}

/// A [`McClient`] that does not keep it alive.
#[derive(Clone)]
pub struct WeakMcClient {
    inner: Weak<Inner>,
}

impl WeakMcClient {
    pub fn upgrade(&self) -> Option<McClient> {
        self.inner.upgrade().map(|inner| McClient { inner })
    }
}

struct Inner {
    handle: McHandle,
    state: RefCell<State>,
}

impl Drop for Inner {
    fn drop(&mut self) {
        // Whoever is owed a reply is going too.
        self.handle.close();
    }
}

#[derive(Default)]
struct State {
    origin: Option<Url>,
    token: String,
    /// What it was last opened to serve (empty: whichever it finds); None
    /// while closed. The status follows only once it is delivered.
    open_for: Option<String>,
    status: Status,
    /// The ready connection, as the last status said.
    connection: Option<u64>,
    subscriptions: BTreeMap<SubId, Subscription>,
    replies: HashMap<u64, Pending>,
    next_listener: ListenerId,
    status_listeners: Vec<(ListenerId, Option<StatusListener>)>,
    checked_listeners: Vec<(ListenerId, Option<CheckedListener>)>,
    renewed_listeners: Vec<(ListenerId, Option<RenewedListener>)>,
    /// When the credential runs out; None when it never does or is unknown.
    expires_at: Option<DateTime<Utc>>,
    /// None: [`DEFAULT_RENEW_WITHIN`].
    renew_within: Option<chrono::TimeDelta>,
    /// Who waits on a renewal in flight, by the session it is for;
    /// empty while none is. `renew_posted` is the sessions a renew
    /// request is out for.
    renewing: Vec<((Option<Url>, String), Renewed)>,
    renew_posted: Vec<(Option<Url>, String)>,
    /// The timings set on it, for [`McClient::copy_timings_to`].
    timings: Timings,
}

/// The timings set on a client; none set keeps the driver's own.
#[derive(Clone, Default)]
struct Timings {
    retry_delays: Option<Vec<Duration>>,
    ping_interval: Option<Duration>,
    pong_timeout: Option<Duration>,
    setup_timeout: Option<Duration>,
    probe_timeout: Option<Duration>,
    steady_after: Option<Duration>,
}

struct Subscription {
    shape: Value,
    // Taken out while it runs, so it may call back into the client.
    on_frame: Option<FrameHandler>,
    resume: Option<Resume>,
    resumes: bool,
}

enum Pending {
    Value(Reply),
    Bytes(BytesReply),
}

/// A request for the MC's origin carrying the access token, for streams the
/// socket does not carry (a device's screen through /api/device-hub).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AuthorizedRequest {
    pub url: Url,
    /// The `Authorization` header's value.
    pub authorization: String,
}

impl McClient {
    pub fn new(handle: McHandle) -> Self {
        Self {
            inner: Rc::new(Inner {
                handle,
                state: RefCell::default(),
            }),
        }
    }

    pub fn downgrade(&self) -> WeakMcClient {
        WeakMcClient {
            inner: Rc::downgrade(&self.inner),
        }
    }

    pub fn handle(&self) -> &McHandle {
        &self.inner.handle
    }

    /// Takes in what the connection said. Every event the sink got, in order.
    pub fn deliver(&self, event: McEvent) {
        match event {
            McEvent::Status(status) => self.take_status(status),
            McEvent::Frame {
                id,
                frame,
                switched,
            } => {
                // One queued before the last open or close is for what that left.
                if switched == self.inner.handle.switches() {
                    self.on_frame(id, frame);
                }
            }
            McEvent::Reply { id, result } => {
                let pending = self.state().replies.remove(&id);
                if let Some(Pending::Value(reply)) = pending {
                    reply(result);
                }
            }
            McEvent::Bytes { id, result } => {
                let pending = self.state().replies.remove(&id);
                if let Some(Pending::Bytes(reply)) = pending {
                    reply(result);
                }
            }
            McEvent::Checked(alive) => self.notify_checked(alive),
        }
    }

    // A new connection is sent every subscription, each from where its owner
    // says it got to; then the status is told.
    fn take_status(&self, status: Status) {
        let resend = {
            let mut state = self.state();
            let resend = status.connection.filter(|c| state.connection != Some(*c));
            state.connection = status.connection;
            state.status = status.clone();
            resend.map(|_| state.subscriptions.keys().copied().collect::<Vec<_>>())
        };
        for id in resend.into_iter().flatten() {
            self.send_sub(id);
        }
        self.notify_status(&status);
    }

    fn on_frame(&self, id: SubId, frame: Frame) {
        let kind = frame
            .get("t")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_owned();
        let handler = {
            let mut state = self.state();
            let Some(subscription) = state.subscriptions.get_mut(&id) else {
                return;
            };
            let handler = subscription.on_frame.take();
            // The MC ended the shape and already forgot it.
            if kind == "end" {
                state.subscriptions.remove(&id);
            }
            handler
        };
        let Some(mut handler) = handler else { return };
        handler(&frame);
        if let Some(subscription) = self.state().subscriptions.get_mut(&id) {
            subscription.on_frame.get_or_insert(handler);
        }
        if kind == "resync" {
            // Fell behind, and the MC dropped the shape: its owner took the
            // offset the MC names, and it is asked for again from there.
            self.send_sub(id);
        }
    }

    fn send_sub(&self, id: SubId) {
        let (connection, resume) = {
            let mut state = self.state();
            let Some(connection) = state.connection else {
                return;
            };
            let Some(subscription) = state.subscriptions.get_mut(&id) else {
                return;
            };
            (connection, subscription.resume.take())
        };
        let resumed = resume.map(|mut resume| (resume(), resume));
        let frame = {
            let mut state = self.state();
            let Some(subscription) = state.subscriptions.get_mut(&id) else {
                return;
            };
            let mut frame = Map::new();
            frame.insert("t".into(), "sub".into());
            frame.insert("id".into(), id.into());
            frame.insert("shape".into(), subscription.shape.clone());
            frame.insert("offset".into(), Value::Null);
            if let Some((fields, resume)) = resumed {
                frame.extend(fields);
                subscription.resume.get_or_insert(resume);
            } else if subscription.resumes {
                // Its resume is running further up (it subscribed from inside
                // it): it sends the subscription itself once it returns.
                return;
            }
            frame
        };
        self.inner.handle.send_sub(connection, frame);
    }

    fn state(&self) -> std::cell::RefMut<'_, State> {
        self.inner.state.borrow_mut()
    }

    /// `origin` is the MC's http(s) origin; the token is its access token.
    pub fn open(&self, origin: Url, token: impl Into<String>) {
        self.open_expecting(origin, token, "");
    }

    /// Opens as [`Self::open`], for an MC that must say it serves
    /// `environment` (empty takes whichever it first says).
    pub fn open_expecting(&self, origin: Url, token: impl Into<String>, environment: &str) {
        let token = token.into();
        {
            let mut state = self.state();
            state.origin = Some(origin.clone());
            state.token = token.clone();
            state.open_for = Some(environment.to_owned());
        }
        self.inner.handle.open_expecting(origin, token, environment);
    }

    pub fn close(&self) {
        self.state().open_for = None;
        self.inner.handle.close();
    }

    /// Drops the socket and connects again. A credential about to run out
    /// is renewed first, as it is before a request; a renewal that is
    /// refused, or unanswered within the attempt's timeout, does not keep it
    /// from connecting (the socket's own answer says what the credential is
    /// worth), and one for a session since left connects nothing.
    pub fn reconnect(&self) {
        if !self.renewal_due() {
            self.inner.handle.reconnect();
            return;
        }
        let client = self.downgrade();
        // Every open and close moves `switches`, so an unchanged count is
        // the same session, even after a close and reopen of the same MC.
        let session = self.inner.handle.switches();
        self.renew(Box::new(move |_| {
            let Some(client) = client.upgrade() else {
                return;
            };
            if client.inner.handle.switches() == session {
                client.inner.handle.reconnect();
            }
        }));
    }

    /// Whether this device has a network. Offline, a drop is not retried until
    /// the network is back.
    pub fn set_online(&self, online: bool) {
        self.inner.handle.set_online(online);
    }

    /// The app came to the foreground: a waiting retry runs now, and a ready
    /// connection is checked ([`McClient::on_checked`]) and replaced if it does
    /// not answer.
    pub fn wake(&self) {
        self.inner.handle.wake();
    }

    /// Tries again now, whatever it was waiting for.
    pub fn retry_now(&self) {
        self.inner.handle.retry_now();
    }

    /// The connection's status as last delivered.
    pub fn status(&self) -> Status {
        self.state().status.clone()
    }

    pub fn phase(&self) -> Phase {
        self.state().status.phase
    }

    pub fn is_ready(&self) -> bool {
        self.state().connection.is_some()
    }

    /// The MC's node name, from its hello.
    pub fn mc(&self) -> String {
        self.state().status.mc.clone()
    }

    /// The environment the MC itself serves; empty until the first hello.
    pub fn environment(&self) -> String {
        self.state().status.environment.clone()
    }

    /// The environment it is open for, said hello or not: the one it was
    /// opened to serve, else the one its MC named. Empty from
    /// [`Self::close`] on (desktop-qt's McClient::openFor).
    pub fn open_for(&self) -> String {
        let state = self.state();
        match state.open_for.as_deref() {
            None => String::new(),
            Some("") => state
                .status
                .descriptor
                .get("environmentId")
                .and_then(Value::as_str)
                .unwrap_or(&state.status.environment)
                .to_owned(),
            Some(expected) => expected.to_owned(),
        }
    }

    /// The http(s) origin the MC was opened at.
    pub fn origin(&self) -> Option<Url> {
        self.state().origin.clone()
    }

    /// Runs `listener` with every new status (phase, readiness, failure...),
    /// after any subscriptions were sent again on a new connection.
    pub fn on_status(&self, listener: impl FnMut(&Status) + 'static) -> ListenerId {
        let mut state = self.state();
        state.next_listener += 1;
        let id = state.next_listener;
        state.status_listeners.push((id, Some(Box::new(listener))));
        id
    }

    /// Runs `listener` when a ping was answered (`true`), or was not in time
    /// and the socket is replaced (`false`).
    pub fn on_checked(&self, listener: impl FnMut(bool) + 'static) -> ListenerId {
        let mut state = self.state();
        state.next_listener += 1;
        let id = state.next_listener;
        state.checked_listeners.push((id, Some(Box::new(listener))));
        id
    }

    /// Runs `listener` with the new expiry when a renewal completes
    /// (desktop-qt's McClient::credentialRenewed): whoever keeps the
    /// credential saves by the new date, while the connection stays
    /// ready and no status changes.
    pub fn on_credential_renewed(
        &self,
        listener: impl FnMut(DateTime<Utc>) + 'static,
    ) -> ListenerId {
        let mut state = self.state();
        state.next_listener += 1;
        let id = state.next_listener;
        state.renewed_listeners.push((id, Some(Box::new(listener))));
        id
    }

    pub fn remove_listener(&self, id: ListenerId) {
        let mut state = self.state();
        state
            .status_listeners
            .retain(|(listener, _)| *listener != id);
        state
            .checked_listeners
            .retain(|(listener, _)| *listener != id);
        state
            .renewed_listeners
            .retain(|(listener, _)| *listener != id);
    }

    fn notify_renewed(&self, at: DateTime<Utc>) {
        let ids: Vec<_> = self
            .state()
            .renewed_listeners
            .iter()
            .map(|(id, _)| *id)
            .collect();
        for id in ids {
            let listener = self
                .state()
                .renewed_listeners
                .iter_mut()
                .find(|(listener, _)| *listener == id)
                .and_then(|(_, listener)| listener.take());
            let Some(mut listener) = listener else {
                continue;
            };
            listener(at);
            if let Some((_, slot)) = self
                .state()
                .renewed_listeners
                .iter_mut()
                .find(|(l, _)| *l == id)
            {
                slot.get_or_insert(listener);
            }
        }
    }

    fn notify_status(&self, status: &Status) {
        let ids: Vec<_> = self
            .state()
            .status_listeners
            .iter()
            .map(|(id, _)| *id)
            .collect();
        for id in ids {
            let listener = self
                .state()
                .status_listeners
                .iter_mut()
                .find(|(listener, _)| *listener == id)
                .and_then(|(_, listener)| listener.take());
            let Some(mut listener) = listener else {
                continue;
            };
            listener(status);
            if let Some((_, slot)) = self
                .state()
                .status_listeners
                .iter_mut()
                .find(|(l, _)| *l == id)
            {
                slot.get_or_insert(listener);
            }
        }
    }

    fn notify_checked(&self, alive: bool) {
        let ids: Vec<_> = self
            .state()
            .checked_listeners
            .iter()
            .map(|(id, _)| *id)
            .collect();
        for id in ids {
            let listener = self
                .state()
                .checked_listeners
                .iter_mut()
                .find(|(listener, _)| *listener == id)
                .and_then(|(_, listener)| listener.take());
            let Some(mut listener) = listener else {
                continue;
            };
            listener(alive);
            if let Some((_, slot)) = self
                .state()
                .checked_listeners
                .iter_mut()
                .find(|(l, _)| *l == id)
            {
                slot.get_or_insert(listener);
            }
        }
    }

    /// Follows `shape`, asked for whole each time it is sent.
    pub fn subscribe(&self, shape: Value, on_frame: impl FnMut(&Frame) + 'static) -> SubId {
        self.add_subscription(shape, Box::new(on_frame), None)
    }

    /// Follows `shape`; `resume` gives what a `sub` frame carries besides its
    /// shape: a stream's `offset`, `handle` and `window`, the shell's `have`.
    /// It is asked each time the frame is sent, so whoever holds the data is
    /// the one to say where it continues.
    pub fn subscribe_resuming(
        &self,
        shape: Value,
        on_frame: impl FnMut(&Frame) + 'static,
        resume: impl FnMut() -> Frame + 'static,
    ) -> SubId {
        self.add_subscription(shape, Box::new(on_frame), Some(Box::new(resume)))
    }

    fn add_subscription(
        &self,
        shape: Value,
        on_frame: FrameHandler,
        resume: Option<Resume>,
    ) -> SubId {
        let id = self.inner.handle.next_id();
        let resumes = resume.is_some();
        self.state().subscriptions.insert(
            id,
            Subscription {
                shape,
                on_frame: Some(on_frame),
                resume,
                resumes,
            },
        );
        self.send_sub(id);
        id
    }

    /// Ends subscription `id`; no frame reaches its handler after this.
    pub fn unsubscribe(&self, id: SubId) {
        let connection = {
            let mut state = self.state();
            if state.subscriptions.remove(&id).is_none() {
                return;
            }
            state.connection
        };
        if let Some(connection) = connection {
            self.inner.handle.send_unsub(connection, id);
        }
    }

    /// Asks a windowed stream for the runs before its window that hold `items`
    /// turn items; a `page` frame answers.
    pub fn more(&self, id: SubId, items: u32) {
        let connection = {
            let state = self.state();
            if !state.subscriptions.contains_key(&id) {
                return;
            }
            state.connection
        };
        if let Some(connection) = connection {
            self.inner.handle.send_more(connection, id, items);
        }
    }

    /// Says terminal subscription `id` has taken its output up to
    /// `sequence`, which opens the MC's window for more.
    pub fn ack(&self, id: SubId, sequence: i64) {
        let connection = {
            let state = self.state();
            if !state.subscriptions.contains_key(&id) {
                return;
            }
            state.connection
        };
        if let Some(connection) = connection {
            self.inner.handle.send_ack(connection, id, sequence);
        }
    }

    /// A client RPC run where `environment` is served. `reply` gets the result,
    /// or why it failed: the MC's error, or "not connected" / "disconnected"
    /// when the socket was not there to carry it.
    pub fn call(
        &self,
        environment: &str,
        method: &str,
        payload: Value,
        reply: impl FnOnce(Result<Value, CallError>) + 'static,
    ) {
        let id = self.expect(Pending::Value(Box::new(reply)));
        self.inner.handle.call(id, environment, method, payload);
    }

    /// `orchestration.dispatchCommand` with a fresh commandId.
    pub fn dispatch_command(
        &self,
        environment: &str,
        mut command: Map<String, Value>,
        reply: impl FnOnce(Result<Value, CallError>) + 'static,
    ) {
        command.insert("commandId".into(), crate::new_uuid().into());
        self.call(
            environment,
            "orchestration.dispatchCommand",
            Value::Object(command),
            reply,
        );
    }

    /// POSTs `body` to `path` of the MC's origin (its HTTP API, for answers
    /// too large for the socket, as `/api/pull-requests/diff`), with the
    /// access token. A refusal's error is the body's `message`, `detail` or
    /// `_tag`, else the HTTP status; its detail is then the body.
    ///
    /// Made within [`McClient::set_renew_within`] of the credential running
    /// out, it renews it first (`/api/auth/session/renew`): the socket is not
    /// touched, and a renewal that fails fails only the request that needed it.
    pub fn post(
        &self,
        path: &str,
        body: Value,
        reply: impl FnOnce(Result<Value, CallError>) + 'static,
    ) {
        if !self.renewal_due() {
            let id = self.expect(Pending::Value(Box::new(reply)));
            self.inner.handle.post(id, path, body);
            return;
        }
        let client = self.downgrade();
        let path = path.to_owned();
        self.renew(Box::new(move |renewed| match (renewed, client.upgrade()) {
            (Err(error), _) => reply(Err(error)),
            (Ok(()), Some(client)) => {
                let id = client.expect(Pending::Value(Box::new(reply)));
                client.inner.handle.post(id, &path, body);
            }
            (Ok(()), None) => {}
        }));
    }

    /// The credential runs out at `expires_at` (None: never, or unknown).
    pub fn set_credential_expiry(&self, expires_at: Option<DateTime<Utc>>) {
        self.state().expires_at = expires_at;
    }

    pub fn credential_expiry(&self) -> Option<DateTime<Utc>> {
        self.state().expires_at
    }

    /// How long before the credential runs out a request renews it.
    pub fn set_renew_within(&self, within: chrono::TimeDelta) {
        self.state().renew_within = Some(within);
    }

    fn renewal_due(&self) -> bool {
        let state = self.state();
        let within = state.renew_within.unwrap_or(DEFAULT_RENEW_WITHIN);
        state.origin.is_some() && state.expires_at.is_some_and(|at| at - Utc::now() <= within)
    }

    // One renewal at a time; whoever asks meanwhile waits on it.
    fn renew(&self, done: Renewed) {
        // The session this renewal is for: a reply that lands after
        // the client opened (or closed) another writes no expiry
        // over that session's.
        let opened = {
            let mut state = self.state();
            let opened = (state.origin.clone(), state.token.clone());
            state.renewing.push((opened.clone(), done));
            if state.renew_posted.contains(&opened) {
                return;
            }
            state.renew_posted.push(opened.clone());
            opened
        };
        let client = self.downgrade();
        let id = self.expect(Pending::Value(Box::new(
            move |result: Result<Value, CallError>| {
                let Some(client) = client.upgrade() else {
                    return;
                };
                let still_open = {
                    let state = client.state();
                    state.origin == opened.0 && state.token == opened.1
                };
                let expires_at = result.as_ref().ok().and_then(|body| {
                    let at = body.get("expiresAt")?.as_str()?;
                    DateTime::parse_from_rfc3339(at).ok()
                });
                let renewed = match (result, expires_at) {
                    (Ok(_), Some(at)) => {
                        if still_open {
                            client.state().expires_at = Some(at.with_timezone(&Utc));
                        }
                        Ok(())
                    }
                    (Ok(_), None) => Err(CallError::new(
                        "The environment credential could not be renewed (no expiry).",
                    )),
                    (Err(error), _) => Err(CallError {
                        message: format!(
                            "The environment credential could not be renewed ({}).",
                            error.message
                        ),
                        detail: error.detail,
                    }),
                };
                // A reply for a session the client left renews
                // nothing here: its waiters fail rather than run
                // against the session now open.
                let renewed = if still_open {
                    renewed
                } else {
                    Err(CallError::new(
                        "The environment credential could not be renewed (the session changed).",
                    ))
                };
                let waiting: Vec<Renewed> = {
                    let mut state = client.state();
                    state.renew_posted.retain(|posted| *posted != opened);
                    state
                        .renewing
                        .extract_if(.., |(for_session, _)| *for_session == opened)
                        .map(|(_, done)| done)
                        .collect()
                };
                for done in waiting {
                    done(renewed.clone());
                }
                if still_open
                    && renewed.is_ok()
                    && let Some(at) = client.credential_expiry()
                {
                    client.notify_renewed(at);
                }
            },
        )));
        self.inner.handle.renew(id);
    }

    /// GETs `path` of the MC's origin (its HTTP API, as `/api/auth/session`)
    /// with the access token. A refusal reads as a [`McClient::post`]'s does.
    pub fn get(&self, path: &str, reply: impl FnOnce(Result<Value, CallError>) + 'static) {
        let id = self.expect(Pending::Value(Box::new(reply)));
        self.inner.handle.get(id, path);
    }

    /// POSTs `bytes` to a signed URL the MC handed out (`relativeUrl`, as
    /// `attachments.createUploadUrl`'s): the URL is its own authorization.
    pub fn upload(
        &self,
        relative_url: &str,
        bytes: Vec<u8>,
        mime_type: &str,
        reply: impl FnOnce(Result<Value, CallError>) + 'static,
    ) {
        let id = self.expect(Pending::Value(Box::new(reply)));
        self.inner.handle.upload(id, relative_url, bytes, mime_type);
    }

    /// GETs a signed URL the MC handed out (`assets.createUrl`'s
    /// `relativeUrl`) and gives its bytes, or why it could not be read.
    pub fn download(
        &self,
        relative_url: &str,
        reply: impl FnOnce(Result<Vec<u8>, CallError>) + 'static,
    ) {
        let id = self.expect(Pending::Bytes(Box::new(reply)));
        self.inner.handle.download(id, relative_url);
    }

    fn expect(&self, pending: Pending) -> u64 {
        let id = self.inner.handle.next_id();
        self.state().replies.insert(id, pending);
        id
    }

    /// A request for `path` (and `query`), both percent-encoded, on the MC's
    /// origin carrying the access token. `socket`: its ws(s) twin. None before
    /// the client was opened.
    pub fn request(&self, path: &str, query: &str, socket: bool) -> Option<AuthorizedRequest> {
        let state = self.state();
        let mut url = state.origin.clone()?;
        if socket {
            let scheme = if url.scheme() == "https" { "wss" } else { "ws" };
            url.set_scheme(scheme).ok()?;
        }
        // Already encoded: an MC's hubBasePath carries `mcs/<name%40host>`.
        url.set_path(path);
        url.set_query((!query.is_empty()).then_some(query));
        url.set_fragment(None);
        Some(AuthorizedRequest {
            url,
            authorization: format!("Bearer {}", state.token),
        })
    }

    pub fn set_retry_delays(&self, delays: Vec<Duration>) {
        self.state().timings.retry_delays = Some(delays.clone());
        self.inner.handle.set_retry_delays(delays);
    }

    pub fn set_ping_interval(&self, interval: Duration) {
        self.state().timings.ping_interval = Some(interval);
        self.inner.handle.set_ping_interval(interval);
    }

    /// How long a ping may go unanswered before the connection counts as dead.
    pub fn set_pong_timeout(&self, timeout: Duration) {
        self.state().timings.pong_timeout = Some(timeout);
        self.inner.handle.set_pong_timeout(timeout);
    }

    pub fn set_setup_timeout(&self, timeout: Duration) {
        self.state().timings.setup_timeout = Some(timeout);
        self.inner.handle.set_setup_timeout(timeout);
    }

    pub fn set_probe_timeout(&self, timeout: Duration) {
        self.state().timings.probe_timeout = Some(timeout);
        self.inner.handle.set_probe_timeout(timeout);
    }

    /// How long a connection check waits for an answer.
    pub fn probe_timeout(&self) -> Duration {
        self.state()
            .timings
            .probe_timeout
            .unwrap_or(crate::core::DEFAULT_PROBE_TIMEOUT)
    }

    pub fn set_steady_after(&self, after: Duration) {
        self.state().timings.steady_after = Some(after);
        self.inner.handle.set_steady_after(after);
    }

    /// Gives `other` the timings set on this client, and when to renew its
    /// credential: a saved environment's client keeps the shell's
    /// (desktop-qt's SavedEnvironmentsController::connectTo).
    pub fn copy_timings_to(&self, other: &McClient) {
        let (timings, renew_within) = {
            let state = self.state();
            (state.timings.clone(), state.renew_within)
        };
        if let Some(delays) = timings.retry_delays {
            other.set_retry_delays(delays);
        }
        if let Some(interval) = timings.ping_interval {
            other.set_ping_interval(interval);
        }
        if let Some(timeout) = timings.pong_timeout {
            other.set_pong_timeout(timeout);
        }
        if let Some(timeout) = timings.setup_timeout {
            other.set_setup_timeout(timeout);
        }
        if let Some(timeout) = timings.probe_timeout {
            other.set_probe_timeout(timeout);
        }
        if let Some(after) = timings.steady_after {
            other.set_steady_after(after);
        }
        if let Some(within) = renew_within {
            other.set_renew_within(within);
        }
    }
}
