//! The preview automation host against an MC that sends agents' actions in
//! any order: pages answer their scripts when the run says, and time passes
//! in steps. One page does one action at a time, in the order asked; an
//! action whose caller gave up is never started; every action is answered
//! once, before the MC's own deadline. A tab's count of clicks, which the
//! user's cue rings on, grows once for each click that landed there, as the
//! page says it did, and says where, though the page is another by then. It
//! grows for nothing else, the user taking over included.

mod common;

use std::cell::RefCell;
use std::rc::Rc;

use common::FakeMc;
use hal_c2_shell::Launch;
use hal_c2_shell::mc::SubId;
use hal_c2_shell::preview_automation::{AutomationPage, PreviewAutomationHost, ScriptDone};
use ljos::App;
use ljos::prelude::Engine;
use ljos::testing::TestWindow;
use proptest::prelude::*;
use serde_json::{Value as Json, json};

/// How each takes a click: a link's, which starts a load; by script only;
/// a real one, which its runtime saw or not as the run says.
const TABS: [&str; 3] = ["tab-a", "tab-b", "tab-c"];
/// How finely time passes, and so how late an answer may seem to come.
const STEP_MS: u64 = 25;
/// Where a click is aimed, and where one by script lands.
const AIMED: (u64, u64) = (10, 20);
const BY_SCRIPT: (u64, u64) = (30, 40);

#[derive(Clone, Debug)]
enum Act {
    /// An agent evaluates in tab `0`, giving up after `1` ms.
    Ask(usize, i64),
    /// An agent clicks in tab `0`, giving up after `1` ms.
    Click(usize, i64),
    /// The user clicks or types in tab `0` themselves.
    TakeOver(usize),
    /// Tab `0`'s page goes to another address.
    Leave(usize),
    /// Tab `0`'s oldest unanswered script answers; one that looks for a
    /// real click saw it if `1`.
    Answer(usize, bool),
    /// Time passes.
    Wait(u64),
}

fn act() -> impl Strategy<Value = Act> {
    prop_oneof![
        3 => (0..TABS.len(), prop_oneof![Just(400i64), Just(1_000), Just(5_000)])
            .prop_map(|(tab, timeout)| Act::Ask(tab, timeout)),
        3 => (0..TABS.len(), prop_oneof![Just(400i64), Just(1_000), Just(5_000)])
            .prop_map(|(tab, timeout)| Act::Click(tab, timeout)),
        1 => (0..TABS.len()).prop_map(Act::TakeOver),
        2 => (0..TABS.len()).prop_map(Act::Leave),
        5 => (0..TABS.len(), any::<bool>()).prop_map(|(tab, saw)| Act::Answer(tab, saw)),
        2 => (50u64..2_000).prop_map(Act::Wait),
    ]
}

/// A script a page was given: the request it is for, what it does, and its
/// answer.
struct Script {
    request: usize,
    does: Does,
    done: Option<ScriptDone>,
}

#[derive(Clone, Copy, PartialEq)]
enum Does {
    Evaluate,
    /// Finds where to click.
    Aim,
    /// Looks whether the page saw the real click.
    Look,
    /// Clicks there, where no real click was taken or seen.
    Click,
}

impl Does {
    /// What `script` does: the runtime operation it calls comes last.
    fn of(script: &str) -> Does {
        [
            ("clickTarget", Does::Aim),
            ("clicked", Does::Look),
            ("clickScript", Does::Click),
        ]
        .into_iter()
        .filter_map(|(op, does)| script.rfind(&format!("(\"{op}\", ")).map(|at| (at, does)))
        .max_by_key(|(at, _)| *at)
        .map_or(Does::Evaluate, |(_, does)| does)
    }

    fn answer(self, saw: bool) -> &'static str {
        match self {
            Does::Evaluate => r#"{"done":true,"value":"1"}"#,
            Does::Aim => r#"{"ok":true,"value":{"x":10,"y":20}}"#,
            Does::Look if saw => r#"{"ok":true,"value":{}}"#,
            Does::Look => r#"{"ok":true,"value":null}"#,
            Does::Click => r#"{"ok":true,"value":{"x":30,"y":40}}"#,
        }
    }
}

/// What every page saw, and what was wrong when it saw it.
#[derive(Default)]
struct Seen {
    /// Each tab's scripts, in the order they were run.
    scripts: Vec<Vec<Script>>,
    /// Where each click landed in each tab, as far as its page has said.
    landed: [Vec<(u64, u64)>; TABS.len()],
    /// The request each tab was last aimed at for: a look does not say its
    /// own.
    aimed: [usize; TABS.len()],
    broken: Vec<String>,
}

/// Each tab's count of clicks as last published, and where it said each
/// landed as it grew.
#[derive(Default)]
struct Rings {
    count: [u64; TABS.len()],
    grew: [Vec<(u64, u64)>; TABS.len()],
}

impl Rings {
    fn publish(&mut self, activity: &Json) {
        for (tab, id) in TABS.iter().enumerate() {
            let entry = &activity[*id];
            let count = entry["clicks"].as_u64().unwrap_or(0);
            let on = |axis: &str| entry["clicked"][axis].as_f64().unwrap_or(-1.0) as u64;
            for _ in self.count[tab]..count {
                self.grew[tab].push((on("x"), on("y")));
            }
            self.count[tab] = count;
        }
    }
}

struct Page {
    tab: usize,
    mc: Rc<FakeMc>,
    seen: Rc<RefCell<Seen>>,
    /// The tab each request was for.
    asked: Rc<RefCell<Vec<usize>>>,
}

fn answered(mc: &FakeMc, request: usize) -> usize {
    let id = format!("request-{request}");
    mc.calls
        .borrow()
        .iter()
        .filter(|(_, method, payload)| {
            method == "previewAutomation.respond" && payload["requestId"] == json!(id)
        })
        .count()
}

impl AutomationPage for Page {
    fn run_script(&self, _: &Engine, script: &str, done: ScriptDone) {
        let does = Does::of(script);
        let mut seen = self.seen.borrow_mut();
        let request = match does {
            Does::Look => seen.aimed[self.tab],
            _ => (0..self.asked.borrow().len())
                .find(|n| script.contains(&format!("'req-{n}'")))
                .unwrap_or(usize::MAX),
        };
        if does == Does::Aim {
            seen.aimed[self.tab] = request;
        }
        if answered(&self.mc, request) > 0 {
            seen.broken
                .push(format!("request {request} ran after it was answered"));
        }
        // One action at a time, in the order asked.
        let asked = self.asked.borrow();
        for earlier in (0..request).filter(|n| asked[*n] == self.tab) {
            if answered(&self.mc, earlier) == 0 {
                seen.broken.push(format!(
                    "request {request} ran while {earlier} was unanswered"
                ));
            }
        }
        // A click's looks, and the click by script, come after its aim.
        if let Some(last) = seen.scripts[self.tab].last().map(|s| s.request)
            && (last > request || (last == request && !matches!(does, Does::Look | Does::Click)))
        {
            seen.broken
                .push(format!("request {request} ran after {last}"));
        }
        seen.scripts[self.tab].push(Script {
            request,
            does,
            done: Some(done),
        });
    }
    fn url(&self, _: &Engine) -> String {
        "http://localhost:5173/".into()
    }
    fn title(&self, _: &Engine) -> String {
        String::new()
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
    /// The first tab takes real clicks, each on a link: the load it starts
    /// is the page seeing it. The second is clicked by script. The third
    /// takes real clicks too, and says when it is looked at whether it saw
    /// one.
    fn click(&self, _: &Engine, _: f64, _: f64) -> bool {
        if self.tab == 0 {
            self.seen.borrow_mut().landed[self.tab].push(AIMED);
        }
        self.tab != 1
    }
    fn loads_started(&self, _: &Engine) -> u64 {
        if self.tab == 0 {
            self.seen.borrow().landed[self.tab].len() as u64
        } else {
            0
        }
    }
}

struct Sut {
    engine: Engine,
    window: TestWindow,
    mc: Rc<FakeMc>,
    subscription: SubId,
    seen: Rc<RefCell<Seen>>,
    asked: Rc<RefCell<Vec<usize>>>,
    /// When each request was sent, in ms of the run, and its time limit.
    sent: Vec<(u64, i64)>,
    /// When each request's first answer came, to the step it came in.
    answered_at: Vec<Option<u64>>,
    now_ms: u64,
    rings: Rc<RefCell<Rings>>,
    host: PreviewAutomationHost,
}

impl Sut {
    fn new() -> Sut {
        let engine = App::new("test")
            .register(hal_c2_shell::register)
            .build_engine();
        let window = TestWindow::new(&engine, 100.0, 100.0);
        let mc = Rc::new(FakeMc::default());
        hal_c2_shell::start(&engine, &Launch::default(), mc.clone());
        let host = PreviewAutomationHost::new(mc.clone(), "prop");
        host.set_mcs(&[("mc".into(), "env".into())]);
        let subscription = mc
            .subscriptions()
            .into_iter()
            .find(|(_, shape)| shape["host"]["clientId"] == json!("prop"))
            .map(|(id, _)| id)
            .expect("the host is offered to the MC");
        mc.frame_to(
            &engine,
            subscription,
            json!({"t": "previewAutomation",
                   "event": {"type": "connected", "connectionId": "c1"}}),
        );
        let seen = Rc::new(RefCell::new(Seen {
            scripts: TABS.iter().map(|_| Vec::new()).collect(),
            landed: Default::default(),
            aimed: [usize::MAX; TABS.len()],
            broken: Vec::new(),
        }));
        let rings = Rc::new(RefCell::new(Rings::default()));
        let published = rings.clone();
        host.set_on_activity(move |_, activity| published.borrow_mut().publish(activity));
        let asked = Rc::new(RefCell::new(Vec::new()));
        for (tab, id) in TABS.iter().enumerate() {
            let page = Rc::new(Page {
                tab,
                mc: mc.clone(),
                seen: seen.clone(),
                asked: asked.clone(),
            });
            host.attach(&engine, "thread-1", id, page);
        }
        Sut {
            engine,
            window,
            mc,
            subscription,
            seen,
            asked,
            sent: Vec::new(),
            answered_at: Vec::new(),
            now_ms: 0,
            rings,
            host,
        }
    }

    /// An agent asks for `operation` in `tab`; `input` is made with the
    /// text its scripts are known by.
    fn ask(&mut self, tab: usize, operation: &str, timeout: i64, input: impl Fn(&str) -> Json) {
        let n = self.asked.borrow().len();
        self.asked.borrow_mut().push(tab);
        self.sent.push((self.now_ms, timeout));
        self.answered_at.push(None);
        let request = json!({
            "requestId": format!("request-{n}"), "threadId": "thread-1",
            "tabId": TABS[tab], "tabIdExplicit": true, "operation": operation,
            "input": input(&format!("'req-{n}'")), "timeoutMs": timeout,
        });
        self.mc.frame_to(
            &self.engine,
            self.subscription,
            json!({"t": "previewAutomation",
                   "event": {"type": "request", "connectionId": "c1",
                             "request": request}}),
        );
    }

    fn apply(&mut self, act: &Act) {
        match *act {
            Act::Ask(tab, timeout) => {
                self.ask(tab, "evaluate", timeout, |id| json!({"expression": id}));
            }
            Act::Click(tab, timeout) => {
                self.ask(
                    tab,
                    "click",
                    timeout,
                    |id| json!({"selector": format!("[id={id}]")}),
                );
            }
            Act::TakeOver(tab) => self.host.human_input(&self.engine, TABS[tab]),
            Act::Leave(tab) => self.host.url_changed(&self.engine, TABS[tab]),
            Act::Answer(tab, saw) => {
                let next = self.seen.borrow_mut().scripts[tab]
                    .iter_mut()
                    .find_map(|s| s.done.take().map(|done| (s.request, s.does, done)));
                if let Some((request, does, done)) = next {
                    // One the agent gave up on, or the user interrupted, is
                    // no longer the agent clicking.
                    let lands = does == Does::Click || (does == Does::Look && saw);
                    if lands && answered(&self.mc, request) == 0 {
                        let at = if does == Does::Click {
                            BY_SCRIPT
                        } else {
                            AIMED
                        };
                        self.seen.borrow_mut().landed[tab].push(at);
                    }
                    done(&self.engine, Some(does.answer(saw).to_owned()));
                }
            }
            Act::Wait(ms) => {
                // In steps, so each answer's time is known to within one.
                let mut left = ms;
                while left > 0 {
                    let step = left.min(STEP_MS);
                    self.now_ms += step;
                    self.window.advance(step).unwrap();
                    self.note_answers();
                    left -= step;
                }
            }
        }
        // What the host queued for now.
        self.window.advance(0).unwrap();
        self.note_answers();
    }

    fn note_answers(&mut self) {
        for (n, at) in self.answered_at.iter_mut().enumerate() {
            if at.is_none() && answered(&self.mc, n) > 0 {
                *at = Some(self.now_ms);
            }
        }
    }

    fn check(&self) -> Result<(), TestCaseError> {
        let broken = self.seen.borrow().broken.clone();
        prop_assert!(broken.is_empty(), "{broken:?}");
        prop_assert_eq!(
            self.rings.borrow().grew.clone(),
            self.seen.borrow().landed.clone(),
            "the counts grew other than once, where it landed, for each click"
        );
        for (n, (sent, timeout)) in self.sent.iter().enumerate() {
            let times = answered(&self.mc, n);
            prop_assert!(times <= 1, "request {n} was answered {times} times");
            let waited = (self.answered_at[n].unwrap_or(self.now_ms) - sent) as i64;
            prop_assert!(
                waited < *timeout,
                "request {n} was answered or still waits after {waited}ms of its {timeout}ms"
            );
        }
        Ok(())
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(64))]

    #[test]
    fn agents_actions_take_turns_and_are_answered_in_time(
        acts in prop::collection::vec(act(), 1..40)
    ) {
        let mut sut = Sut::new();
        for act in &acts {
            sut.apply(act);
            sut.check()?;
        }
        // Every action is answered in the end.
        sut.apply(&Act::Wait(10_000));
        sut.check()?;
        for n in 0..sut.sent.len() {
            prop_assert_eq!(answered(&sut.mc, n), 1, "request {}", n);
        }
    }
}
