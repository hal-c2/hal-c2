//! The desktop as the browser agents drive it (`PreviewAutomationHost`)
//! against an MC (mobile-qt's tst_PreviewAutomationHostProp and
//! tst_PreviewAutomationHostRegression, ported). The MC ends the host's
//! registration, the connection comes again, the window gains and loses
//! focus, and agents ask for actions: quick ones, ones the page never
//! finishes, a status while another action waits, actions on a tab the user
//! closes meanwhile, one naming no tab beside one naming the tab that is
//! current, and one on a tab with no page. After every step the host is
//! registered once under the same client id, knows the connection the MC
//! gave it last, has told that connection whether the window has focus, and
//! every request was answered once, on the connection it came on, before
//! its deadline. One page runs one action at a time. And the client id is
//! the same for one HAL-C2 home, another for another.

mod common;

use std::cell::{Cell, RefCell};
use std::rc::Rc;

use common::FakeMc;
use hal_c2_shell::Launch;
use hal_c2_shell::mc::{Mc, SubId};
use hal_c2_shell::preview_automation::{
    AutomationPage, PreviewAutomationHost, ScriptDone, machine_client_id, tag,
};
use ljos::App;
use ljos::prelude::Engine;
use ljos::testing::TestWindow;
use proptest::prelude::*;
use serde_json::{Value as Json, json};

const CLIENT: &str = "desktop-prop";
const TAB: &str = "tab-1";
const THREAD: &str = "thread-1";
/// How finely time passes, and so how late an answer may seem to come.
const STEP_MS: u64 = 25;

/// A page whose scripts answer at once, or never while it hangs.
#[derive(Default)]
struct Page {
    hanging: Cell<bool>,
    /// Scripts it was given while hanging, never answered.
    held: Cell<u32>,
    /// A size change is outstanding (a person's pick, say).
    busy: Cell<bool>,
    /// Sizes it was told to draw at.
    resized: Cell<u32>,
    held_done: RefCell<Vec<ScriptDone>>,
}

impl AutomationPage for Page {
    fn run_script(&self, engine: &Engine, _: &str, done: ScriptDone) {
        if self.hanging.get() {
            self.held.set(self.held.get() + 1);
            self.held_done.borrow_mut().push(done);
            return;
        }
        done(
            engine,
            Some(json!({"done": true, "value": "42"}).to_string()),
        );
    }
    fn run_isolated(&self, engine: &Engine, _: &str, done: ScriptDone) {
        if self.hanging.get() {
            self.held.set(self.held.get() + 1);
            self.held_done.borrow_mut().push(done);
            return;
        }
        done(engine, Some(json!({"ok": true, "value": {}}).to_string()));
    }
    fn grab(&self, engine: &Engine, done: hal_c2_shell::preview_automation::GrabDone) {
        done(
            engine,
            Some(json!({"mimeType": "image/png", "data": "AA==", "width": 8, "height": 8})),
        );
    }
    fn url(&self, _: &Engine) -> String {
        "http://localhost:5173/".into()
    }
    fn title(&self, _: &Engine) -> String {
        "Page".into()
    }
    fn loading(&self, _: &Engine) -> bool {
        false
    }
    fn load(&self, _: &Engine, _: &str) {}
    fn dev_tools_open(&self, _: &Engine) -> bool {
        false
    }
    fn on_screen(&self, _: &Engine) -> bool {
        true
    }
    fn viewport(&self, _: &Engine) -> (i32, i32) {
        (1280, 800)
    }
    fn resizing(&self, _: &Engine) -> bool {
        self.busy.get()
    }
    fn set_viewport(&self, _: &Engine, _: Option<(i32, i32)>) {
        self.resized.set(self.resized.get() + 1);
    }
}

struct Sut {
    engine: Engine,
    window: TestWindow,
    mc: Rc<FakeMc>,
    host: PreviewAutomationHost,
    page: Rc<Page>,
    /// The connection the MC last gave the host.
    current: String,
    connections: u32,
    requests: u32,
    now_ms: u64,
    /// When each request was sent, and its time limit.
    sent: Vec<(String, u64, i64)>,
    /// When each answer reached the MC, by request id, as the clock read
    /// when it was first seen (at most a step late).
    arrived: RefCell<Vec<(String, u64)>>,
    /// The calls already looked through for answers.
    noted: Cell<usize>,
}

impl Sut {
    fn new() -> Sut {
        let engine = App::new("test")
            .register(hal_c2_shell::register)
            .build_engine();
        let window = TestWindow::new(&engine, 100.0, 100.0);
        let mc = Rc::new(FakeMc::default());
        hal_c2_shell::start(&engine, &Launch::default(), mc.clone());
        let host = PreviewAutomationHost::new(mc.clone(), CLIENT);
        host.set_mcs(&[("mc".into(), "env".into())]);
        let page = Rc::new(Page::default());
        host.attach(&engine, THREAD, TAB, page.clone());
        let mut sut = Sut {
            engine,
            window,
            mc,
            host,
            page,
            current: String::new(),
            connections: 0,
            requests: 0,
            now_ms: 0,
            sent: Vec::new(),
            arrived: RefCell::default(),
            noted: Cell::new(0),
        };
        sut.connect();
        sut
    }

    /// The subscription the MC follows the host by now, if one.
    fn live(&self) -> Option<SubId> {
        self.mc
            .subscriptions()
            .into_iter()
            .rev()
            .find(|(_, shape)| shape["host"]["clientId"] == json!(CLIENT))
            .map(|(id, _)| id)
    }

    fn hosts(&self) -> usize {
        self.mc
            .subscriptions()
            .iter()
            .filter(|(_, shape)| shape["host"]["clientId"] == json!(CLIENT))
            .count()
    }

    /// Notes when the answers the MC got since the last look came.
    fn note(&self) {
        let calls = self.mc.calls.borrow();
        for (_, method, payload) in &calls[self.noted.get()..] {
            if method == "previewAutomation.respond" {
                let id = payload["requestId"].as_str().unwrap_or_default().to_owned();
                self.arrived.borrow_mut().push((id, self.now_ms));
            }
        }
        self.noted.set(calls.len());
    }

    /// When `id`'s first answer came, if it did.
    fn arrival(&self, id: &str) -> Option<u64> {
        self.note();
        self.arrived
            .borrow()
            .iter()
            .find(|(answered, _)| answered == id)
            .map(|(_, at)| *at)
    }

    /// The MC gives the host a new connection on its subscription.
    fn connect(&mut self) {
        self.connections += 1;
        self.current = format!("connection-{}", self.connections);
        let id = self.live().expect("the host is offered to the MC");
        self.mc.frame_to(
            &self.engine,
            id,
            json!({"t": "previewAutomation",
                   "event": {"type": "connected", "connectionId": self.current}}),
        );
        self.window.advance(0).unwrap();
        self.note();
    }

    /// Time passes in steps until `done`, or `max_ms` have.
    fn until(&mut self, max_ms: u64, done: impl Fn(&Sut) -> bool) -> bool {
        let mut left = max_ms;
        loop {
            self.window.advance(0).unwrap();
            self.note();
            if done(self) {
                return true;
            }
            if left == 0 {
                return false;
            }
            let step = left.min(STEP_MS);
            self.now_ms += step;
            self.window.advance(step).unwrap();
            self.note();
            left -= step;
        }
    }

    fn answers(&self, id: &str) -> Vec<Json> {
        self.note();
        self.mc
            .calls
            .borrow()
            .iter()
            .filter(|(_, method, payload)| {
                method == "previewAutomation.respond" && payload["requestId"] == json!(id)
            })
            .map(|(_, _, payload)| payload.clone())
            .collect()
    }

    /// An agent asks for `operation` on `tab` (the current one when empty),
    /// giving up after `timeout` ms.
    fn ask(&mut self, operation: &str, timeout: i64, tab: &str) -> String {
        self.requests += 1;
        let id = format!("preview-{}", self.requests);
        self.sent.push((id.clone(), self.now_ms, timeout));
        let input = if operation == "evaluate" {
            json!({"expression": "6 * 7"})
        } else {
            json!({})
        };
        self.send(json!({
            "requestId": id, "threadId": THREAD, "tabId": tab,
            "tabIdExplicit": !tab.is_empty(), "operation": operation,
            "input": input, "timeoutMs": timeout,
        }));
        id
    }

    fn send(&mut self, request: Json) {
        let id = self.live().expect("the host is registered");
        self.mc.frame_to(
            &self.engine,
            id,
            json!({"t": "previewAutomation",
                   "event": {"type": "request", "connectionId": self.current,
                             "request": request}}),
        );
        self.window.advance(0).unwrap();
        self.note();
    }

    fn answered(&mut self, id: &str, max_ms: u64) -> bool {
        let id = id.to_owned();
        self.until(max_ms, |s| !s.answers(&id).is_empty())
    }

    /// An answer that came once, on the connection the request came on, in
    /// time.
    fn check_answer(
        &mut self,
        id: &str,
        connection: &str,
        ok: bool,
        tag: Option<&str>,
    ) -> Result<(), TestCaseError> {
        prop_assert!(self.answered(id, 5_000), "{id} was not answered");
        let answers = self.answers(id);
        prop_assert_eq!(
            answers.len(),
            1,
            "{} was answered {} times",
            id,
            answers.len()
        );
        let response = &answers[0];
        prop_assert_eq!(&response["clientId"], &json!(CLIENT));
        prop_assert_eq!(&response["connectionId"], &json!(connection));
        prop_assert_eq!(response["ok"].as_bool(), Some(ok), "{}", response);
        if let Some(tag) = tag {
            prop_assert_eq!(&response["error"]["_tag"], &json!(tag), "{}", response);
        }
        self.check_in_time()
    }

    /// Every request was answered at most once so far, each answer came
    /// before its limit, and none still waiting is past it.
    fn check_in_time(&mut self) -> Result<(), TestCaseError> {
        for (id, sent, timeout) in self.sent.clone() {
            let answers = self.answers(&id).len();
            prop_assert!(answers <= 1, "{id} was answered {answers} times");
            let waited = (self.arrival(&id).unwrap_or(self.now_ms) - sent) as i64;
            prop_assert!(
                waited < timeout,
                "{id} {} after {waited}ms of {timeout}",
                if answers == 0 {
                    "still waits"
                } else {
                    "was answered"
                }
            );
        }
        Ok(())
    }

    /// Time runs past every request's limit: each was answered, once.
    fn drain(&mut self) -> Result<(), TestCaseError> {
        let end = self
            .sent
            .iter()
            .map(|(_, sent, timeout)| sent + *timeout as u64)
            .max()
            .unwrap_or(0);
        let left = end.saturating_sub(self.now_ms);
        self.until(left, |_| false);
        for (id, _, _) in self.sent.clone() {
            let answers = self.answers(&id).len();
            prop_assert_eq!(answers, 1, "{} was answered {} times", id, answers);
        }
        Ok(())
    }

    /// Answers the script the page was last given while hanging, as the page
    /// finishing it.
    fn finish_held(&mut self) {
        let done = self
            .page
            .held_done
            .borrow_mut()
            .pop()
            .expect("a held script");
        done(
            &self.engine,
            Some(json!({"done": true, "value": "42"}).to_string()),
        );
        self.window.advance(0).unwrap();
        self.note();
    }

    /// The host is registered once, knows its connection, and has told it
    /// whether the window has focus.
    fn check(&mut self, focused: bool) -> Result<(), TestCaseError> {
        self.window.advance(0).unwrap();
        prop_assert_eq!(self.hosts(), 1, "registered once");
        let live = self.live().unwrap();
        let shape = self
            .mc
            .subscriptions()
            .into_iter()
            .find(|(id, _)| *id == live)
            .unwrap()
            .1;
        prop_assert_eq!(&shape["host"]["clientId"], &json!(CLIENT));
        prop_assert_eq!(&shape["host"]["environmentId"], &json!("env"));
        prop_assert!(
            shape["host"]["supportedOperations"]
                .as_array()
                .unwrap()
                .contains(&json!("snapshot"))
        );
        prop_assert_eq!(self.host.connection_id("mc"), self.current.clone());
        // The connection hears the window's focus as it is now.
        let told = self
            .mc
            .calls
            .borrow()
            .iter()
            .rev()
            .find(|(_, method, payload)| {
                method == "previewAutomation.focusHost"
                    && payload["connectionId"] == json!(self.current)
            })
            .map(|(_, _, payload)| payload["focused"].as_bool());
        prop_assert_eq!(told, Some(Some(focused)), "the connection hears the focus");
        prop_assert_eq!(self.host.focused(), focused);
        self.check_in_time()
    }
}

#[derive(Clone, Debug)]
enum Act {
    Focus(bool),
    /// The MC lets the host go: it registers again, and gets a new
    /// connection.
    End,
    /// The connection drops, and comes again with a new id.
    Drop,
    Quick(&'static str),
    /// The page never answers: the host gives up before the MC would.
    Hang(i64),
    /// Two actions on one tab run one after the other, both in time.
    Queue,
    /// The user closes the tab while the agent's action waits on it.
    Close,
    /// An action naming no tab and one naming the tab, in either order.
    Current {
        named_first: bool,
        timeout: i64,
    },
    /// A tab with no page: the host waits, and gives up before the MC.
    Missing,
}

fn act() -> impl Strategy<Value = Act> {
    prop_oneof![
        2 => any::<bool>().prop_map(Act::Focus),
        1 => Just(Act::End),
        1 => Just(Act::Drop),
        2 => prop_oneof![Just("status"), Just("evaluate"), Just("snapshot"), Just("scroll")]
            .prop_map(Act::Quick),
        1 => (350i64..600).prop_map(Act::Hang),
        1 => Just(Act::Queue),
        1 => Just(Act::Close),
        1 => (any::<bool>(), 350i64..600)
            .prop_map(|(named_first, timeout)| Act::Current { named_first, timeout }),
        1 => Just(Act::Missing),
    ]
}

impl Sut {
    fn apply(&mut self, act: &Act, focused: &mut bool) -> Result<(), TestCaseError> {
        match act {
            Act::Focus(on) => {
                *focused = *on;
                self.host.set_focused(*on);
            }
            Act::End => {
                let id = self.live().unwrap();
                self.mc.frame_to(&self.engine, id, json!({"t": "end"}));
                // The MC forgot the registration.
                self.mc.unsubscribe(id);
                prop_assert!(
                    self.until(2_000, |s| s.live().is_some_and(|n| n != id)),
                    "the host offers itself again"
                );
                self.connect();
            }
            Act::Drop => {
                self.mc.set_ready(&self.engine, false);
                // Offline, the old connection can answer nothing.
                prop_assert_eq!(
                    self.host.connection_id("mc"),
                    "",
                    "the dropped connection is forgotten"
                );
                self.mc.set_ready(&self.engine, true);
                self.connect();
            }
            Act::Quick(operation) => {
                let connection = self.current.clone();
                let id = self.ask(operation, 15_000, TAB);
                self.check_answer(&id, &connection, true, None)?;
            }
            Act::Hang(timeout) => {
                let connection = self.current.clone();
                self.page.hanging.set(true);
                let slow = self.ask("evaluate", *timeout, TAB);
                // A status does not wait behind it.
                let status = self.ask("status", 500, TAB);
                self.check_answer(&status, &connection, true, None)?;
                prop_assert!(self.answers(&slow).is_empty());
                self.check_answer(&slow, &connection, false, Some(tag::TIMEOUT))?;
                self.page.hanging.set(false);
            }
            Act::Queue => {
                let connection = self.current.clone();
                // The first is still on the page when the second comes.
                self.page.hanging.set(true);
                let held = self.page.held.get();
                let first = self.ask("evaluate", 15_000, TAB);
                prop_assert!(self.until(2_000, |s| s.page.held.get() > held));
                let second = self.ask("scroll", 15_000, TAB);
                self.window.advance(0).unwrap();
                prop_assert_eq!(
                    self.page.held.get(),
                    held + 1,
                    "the second waits for the first"
                );
                prop_assert!(self.answers(&second).is_empty());
                self.page.hanging.set(false);
                self.finish_held();
                self.check_answer(&first, &connection, true, None)?;
                self.check_answer(&second, &connection, true, None)?;
            }
            Act::Close => {
                let connection = self.current.clone();
                self.page.hanging.set(true);
                let held = self.page.held.get();
                let id = self.ask("evaluate", 15_000, TAB);
                prop_assert!(self.until(2_000, |s| s.page.held.get() > held));
                self.host.detach(&self.engine, TAB);
                self.check_answer(&id, &connection, false, Some(tag::TAB_UNAVAILABLE))?;
                self.page.hanging.set(false);
                self.host
                    .attach(&self.engine, THREAD, TAB, self.page.clone());
            }
            Act::Current {
                named_first,
                timeout,
            } => {
                let connection = self.current.clone();
                self.page.hanging.set(true);
                let held = self.page.held.get();
                let (first_tab, second_tab) = if *named_first { (TAB, "") } else { ("", TAB) };
                let first = self.ask("evaluate", *timeout, first_tab);
                let second = self.ask("evaluate", 15_000, second_tab);
                prop_assert!(self.until(2_000, |s| s.page.held.get() > held));
                // Only the first is on the page.
                self.window.advance(0).unwrap();
                prop_assert_eq!(self.page.held.get(), held + 1);
                self.page.hanging.set(false);
                self.check_answer(&first, &connection, false, Some(tag::TIMEOUT))?;
                self.check_answer(&second, &connection, true, None)?;
            }
            Act::Missing => {
                let connection = self.current.clone();
                let id = self.ask("evaluate", 400, "tab-gone");
                self.check_answer(&id, &connection, false, Some(tag::REGISTRATION_TIMEOUT))?;
            }
        }
        Ok(())
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(24))]

    #[test]
    fn the_host_stays_registered_once_reports_focus_and_answers_every_request_in_time(
        acts in prop::collection::vec(act(), 1..14)
    ) {
        let mut sut = Sut::new();
        let mut focused = false;
        sut.check(focused)?;
        for act in &acts {
            sut.apply(act, &mut focused)?;
            sut.check(focused)?;
        }
        sut.drain()?;
    }

    #[test]
    fn one_home_is_one_client_id_every_run_two_are_two(name in 0..3usize, other in 0..3usize) {
        let homes = ["hal-c2", "hal-c2-dev", "home"];
        let home = format!("/home/user/.local/state/{}", homes[name]);
        let id = machine_client_id(&home);
        prop_assert!(id.starts_with("desktop-"));
        prop_assert_eq!(machine_client_id(&home), id.clone());
        prop_assert_eq!(machine_client_id(&format!("{home}/")), id.clone());
        let elsewhere = format!("/home/user/.local/state/{}", homes[other]);
        prop_assert_eq!(machine_client_id(&elsewhere) == id, other == name);
    }
}

/// An action naming no tab ran on the current tab beside one naming it: the
/// first waited in the thread's queue, the second in the tab's.
#[test]
fn an_action_on_the_current_tab_waits_for_one_naming_it() {
    let mut sut = Sut::new();
    sut.page.hanging.set(true);
    let connection = sut.current.clone();
    let current = sut.ask("evaluate", 400, "");
    assert!(sut.until(2_000, |s| s.page.held.get() == 1));
    let named = sut.ask("evaluate", 15_000, TAB);
    sut.window.advance(0).unwrap();
    // The named one waits for the page.
    assert_eq!(sut.page.held.get(), 1);
    assert!(sut.answers(&named).is_empty());
    sut.page.hanging.set(false);
    // The first gives up; only then does the second reach the page.
    assert!(sut.answered(&current, 5_000));
    assert_eq!(sut.answers(&current)[0]["connectionId"], json!(connection));
    assert_eq!(sut.answers(&current)[0]["ok"], json!(false));
    assert!(sut.answered(&named, 5_000));
    assert_eq!(sut.answers(&named)[0]["ok"], json!(true));
    assert!(sut.answers(&current).len() == 1);
}

/// A failed open named no tab, so the MC could only guess which new tab of
/// the thread was the one it made, and closed others' with it.
#[test]
fn a_failed_open_names_the_tab_it_made() {
    let mut sut = Sut::new();
    sut.send(json!({
        "requestId": "open", "threadId": THREAD, "tabIdExplicit": false,
        "operation": "open", "input": {"reuseExistingTab": false},
        "timeoutMs": 400,
    }));
    // The MC makes the tab; its page never registers here, so the open fails.
    sut.mc
        .answer(&sut.engine, "preview.open", Ok(json!({"tabId": "tab-new"})));
    assert!(sut.answered("open", 2_000));
    let response = &sut.answers("open")[0];
    assert_eq!(response["ok"], json!(false), "{response}");
    assert_eq!(response["error"]["tabId"], json!("tab-new"), "{response}");
}

/// A person's size pick still outstanding made the page ignore the agent's
/// resize, and the host waited on a size that never came until the agent's
/// own wait ran out. It now refuses at once, and takes the resize after.
#[test]
fn a_resize_during_a_pending_pick_is_refused_at_once() {
    let inputs = [
        json!({"mode": "freeform", "width": 390, "height": 844}),
        json!({"mode": "preset", "preset": "iphone-se"}),
        // Fill is a resize too: it was reported as done while the page stayed
        // device-sized.
        json!({"mode": "fill"}),
    ];
    for input in inputs {
        // The agent's wait is long: only an answer from the host ends this
        // in time.
        let mut sut = Sut::new();
        sut.page.busy.set(true);
        sut.send(json!({
            "requestId": "resize", "threadId": THREAD, "tabId": TAB,
            "tabIdExplicit": true, "operation": "resize", "input": input,
            "timeoutMs": 60_000,
        }));
        assert!(sut.answered("resize", 3_000), "{input}");
        let response = &sut.answers("resize")[0];
        assert_eq!(response["ok"], json!(false), "{response}");
        assert_eq!(
            response["error"]["_tag"],
            json!(tag::VIEWPORT_BUSY),
            "{response}"
        );
        assert!(
            response["error"]["message"]
                .as_str()
                .unwrap()
                .contains("already in progress"),
            "{response}"
        );
        assert_eq!(sut.page.resized.get(), 0);
    }
}
