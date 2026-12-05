//! The requests the "Some requests are slow" warning lists
//! (`controllers::slow_requests::Waiting`), over any order of calls starting
//! and ending and time passing: a tracked call is listed once it has waited
//! its threshold when the time is next told, until it ends; untracked calls
//! never are; and each step says whether the list changed. Port of
//! mobile-qt's tst_SlowRequestsProp.

use hal_c2_shell::controllers::slow_requests::Waiting;
use proptest::prelude::*;

const METHODS: [&str; 9] = [
    "projects.searchEntries",
    "git.listBranches",
    "server.updateProvider",
    "server.updateServer",
    "server.refreshProviders",
    "pullRequests.detail",
    "server.getUsageSummary",
    "previewAutomation.connect",
    "orchestration.subscribeThread",
];

fn tracked(method: &str) -> bool {
    !method.contains("subscribe")
        && !method.starts_with("pullRequests.")
        && method != "server.getUsageSummary"
        && method != "previewAutomation.connect"
}

fn threshold(method: &str) -> i64 {
    match method {
        "server.updateProvider" | "server.updateServer" | "server.refreshProviders" => 120_000,
        _ => 15_000,
    }
}

#[derive(Clone, Debug)]
struct Call {
    id: u64,
    method: &'static str,
    started: i64,
}

#[derive(Clone, Debug, Default)]
struct Model {
    now: i64,
    /// In the order they started.
    waiting: Vec<Call>,
    /// In the order they became slow.
    slow: Vec<u64>,
}

impl Model {
    fn next_deadline(&self) -> Option<i64> {
        self.waiting
            .iter()
            .map(|c| c.started + threshold(c.method))
            .min()
    }

    fn end(&mut self, id: u64) -> bool {
        self.waiting.retain(|c| c.id != id);
        let before = self.slow.len();
        self.slow.retain(|&s| s != id);
        self.slow.len() != before
    }
}

#[derive(Clone, Debug)]
enum Step {
    Start(u64, &'static str),
    End(u64),
    Advance(i64),
}

fn step() -> impl Strategy<Value = Step> {
    prop_oneof![
        2 => (0u64..6, proptest::sample::select(METHODS.to_vec())).prop_map(|(i, m)| Step::Start(i, m)),
        1 => (0u64..6).prop_map(Step::End),
        1 => proptest::sample::select(vec![0i64, 1_000, 14_999, 15_000, 60_000, 120_000]).prop_map(Step::Advance),
    ]
}

fn check(expected: &Model, sut: &Waiting) -> Result<(), TestCaseError> {
    let slow: Vec<u64> = sut.slow().iter().map(|r| r.id).collect();
    prop_assert_eq!(&slow, &expected.slow);
    prop_assert_eq!(sut.tracking(), expected.waiting.len() + expected.slow.len());
    prop_assert_eq!(sut.next_deadline(), expected.next_deadline());
    prop_assert_eq!(sut.description().is_empty(), expected.slow.is_empty());
    Ok(())
}

proptest! {
    /// A tracked call is listed once it waited its threshold, until it ends.
    #[test]
    fn a_tracked_call_is_listed_once_it_waited_its_threshold(steps in proptest::collection::vec(step(), 1..40)) {
        let mut model = Model::default();
        let mut sut = Waiting::default();
        for step in steps {
            match step {
                Step::Start(id, method) => {
                    // The client's ids are never reused, but the list must
                    // not count one twice.
                    let changed = if tracked(method) {
                        let changed = model.end(id);
                        model.waiting.push(Call { id, method, started: model.now });
                        changed
                    } else {
                        false
                    };
                    prop_assert_eq!(sut.start(id, "env", method, model.now), changed);
                }
                Step::End(id) => {
                    let changed = model.end(id);
                    prop_assert_eq!(sut.end(id), changed);
                }
                Step::Advance(by) => {
                    model.now += by;
                    let now = model.now;
                    let (due, waiting): (Vec<Call>, Vec<Call>) = std::mem::take(&mut model.waiting)
                        .into_iter()
                        .partition(|c| now - c.started >= threshold(c.method));
                    model.waiting = waiting;
                    let changed = !due.is_empty();
                    model.slow.extend(due.iter().map(|c| c.id));
                    prop_assert_eq!(sut.advance(now), changed);
                }
            }
            check(&model, &sut)?;
        }
    }

    /// At most 256 calls are tracked, and the newest always is.
    #[test]
    fn the_newest_call_always_gets_room(extra in 1usize..40) {
        let mut w = Waiting::default();
        for id in 0..(Waiting::MAX_TRACKED + extra) as u64 {
            w.start(id, "env", "git.listBranches", 0);
        }
        prop_assert_eq!(w.tracking(), Waiting::MAX_TRACKED);
        w.advance(15_000);
        prop_assert_eq!(w.slow().last().unwrap().id, (Waiting::MAX_TRACKED + extra - 1) as u64);
        prop_assert_eq!(w.slow().first().unwrap().id, extra as u64);
    }
}
