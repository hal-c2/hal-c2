//! `providerNotice` as a state machine over which thread is open, what the
//! MC's config says of each thread's provider, and the notice's dismiss
//! (port of mobile-qt's tst_ProviderNoticeProp). The notice speaks for the
//! open thread's provider only, and for a problem only: a ready provider, or
//! a disabled one, has none. Dismissing hides that problem of that provider
//! on every thread; the same problem reported again stays hidden, a
//! different one shows.

use std::collections::{HashMap, HashSet};

use hal_c2_shell::Launch;
use hal_c2_shell::json::Json;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::navigation::{ORIGIN, project, shell};

const THREADS: [&str; 3] = ["t1", "t2", "t3"];
const INSTANCES: [&str; 2] = ["codex", "claudeAgent"];

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
enum State {
    Ready,
    SignedOut,
    NotInstalled,
    Crashed,
    Broken,
    Disabled,
}

const STATES: [State; 6] = [
    State::Ready,
    State::SignedOut,
    State::NotInstalled,
    State::Crashed,
    State::Broken,
    State::Disabled,
];

/// t1 and t3 run on Codex, t2 on Claude.
fn instance_of(thread: &str) -> &'static str {
    if thread == "t2" {
        INSTANCES[1]
    } else {
        INSTANCES[0]
    }
}

fn name_of(instance: &str) -> &'static str {
    if instance == "codex" {
        "Codex"
    } else {
        "Claude"
    }
}

fn entry(instance: &str, state: State) -> Json {
    let mut provider = json!({
        "instanceId": instance,
        "driver": instance,
        "enabled": state != State::Disabled,
        "installed": state != State::NotInstalled,
        "version": "0.9.0",
        "status": match state {
            State::Ready | State::Broken => "ready",
            State::Disabled => "disabled",
            _ => "error",
        },
        "auth": {"status": if state == State::SignedOut { "unauthenticated" } else { "authenticated" }},
        "setup": {"canAuthenticate": true, "canInstall": true},
    });
    if state == State::Crashed {
        provider["message"] = json!("It exited during startup.");
    }
    if state == State::Broken {
        provider["compatibilityAdvisory"] = json!({"status": "broken"});
    }
    provider
}

fn title(instance: &str, state: State) -> Option<String> {
    let name = name_of(instance);
    match state {
        State::SignedOut => Some(format!("{name} is unauthenticated")),
        State::NotInstalled | State::Crashed => Some(format!("{name} provider status")),
        State::Broken => Some(format!("{name} 0.9.0 is known to be broken")),
        _ => None,
    }
}

/// What it says under the title. Not installed and crashed share a title, so
/// the check needs both to know which report the shell shows.
fn message(instance: &str, state: State) -> Option<String> {
    match state {
        State::SignedOut => Some("Open provider setup to sign in.".into()),
        State::NotInstalled => Some(format!(
            "Open provider setup to install {} on this environment.",
            name_of(instance)
        )),
        State::Crashed => Some("It exited during startup.".into()),
        State::Broken => Some("No models are available for this provider.".into()),
        _ => None,
    }
}

#[derive(Clone, Debug, Default)]
struct Model {
    /// The open thread; none when settings are open.
    open: Option<&'static str>,
    states: HashMap<&'static str, State>,
    dismissed: HashSet<(&'static str, State)>,
}

impl Model {
    fn state_of(&self, instance: &str) -> State {
        self.states.get(instance).copied().unwrap_or(State::Ready)
    }

    fn open_state(&self) -> Option<State> {
        self.open.map(|thread| self.state_of(instance_of(thread)))
    }

    fn shown(&self) -> Option<String> {
        let thread = self.open?;
        let instance = instance_of(thread);
        let state = self.state_of(instance);
        if self.dismissed.contains(&(instance, state)) {
            return None;
        }
        title(instance, state)
    }
}

struct Sut {
    hub: Hub,
    providers: HashMap<&'static str, State>,
}

impl Sut {
    fn new() -> Sut {
        let hub = Hub::with(Launch {
            mc_origin: Some(ORIGIN.into()),
            ..Launch::default()
        });
        hub.mc.set_ready(&hub.engine, true);
        let mut rows = vec![project("a", "p1")];
        for thread in THREADS {
            rows.push(json!(["a", thread, "thread", {
                "id": thread, "projectId": "p1", "title": thread,
                "createdAt": "2026-03-01T00:00:00Z", "updatedAt": "2026-03-01T00:00:00Z",
                "modelSelection": {"instanceId": instance_of(thread), "model": "m"},
            }]));
        }
        shell(&hub, &[("a", "env-1")], rows);
        let sut = Sut {
            hub,
            providers: INSTANCES.iter().map(|i| (*i, State::Ready)).collect(),
        };
        sut.send();
        sut.hub
            .dispatch("settings.navigate", json!({"to": "/settings/general"}));
        sut.hub.advance(0);
        sut
    }

    fn send(&self) {
        let providers: Vec<Json> = INSTANCES
            .iter()
            .map(|instance| entry(instance, self.providers[instance]))
            .collect();
        self.hub.mc.frame(
            &self.hub.engine,
            "config",
            "env-1",
            json!({"t": "config.providers", "providers": providers}),
        );
        self.hub.advance(0);
    }

    fn notice(&self) -> Json {
        self.hub.published("providerNotice")
    }
}

fn check(model: &Model, sut: &Sut) -> Result<(), TestCaseError> {
    sut.hub.advance(0);
    let now = sut.notice();
    match model.shown() {
        None => prop_assert!(now.is_null(), "wanted none; shown {now}"),
        Some(title) => {
            let thread = model.open.unwrap();
            let instance = instance_of(thread);
            prop_assert_eq!(&now["threadKey"], &json!(format!("env-1:{thread}")));
            prop_assert_eq!(&now["title"], &json!(title));
            prop_assert_eq!(
                &now["message"],
                &json!(message(instance, model.open_state().unwrap()).unwrap())
            );
            prop_assert_eq!(&now["instanceId"], &json!(instance));
        }
    }
    Ok(())
}

#[derive(Clone, Debug)]
enum Step {
    Open(Option<&'static str>),
    Report(&'static str, State),
    Dismiss,
}

fn step() -> impl Strategy<Value = Step> {
    prop_oneof![
        3 => proptest::sample::select(vec![None, Some("t1"), Some("t2"), Some("t3")]).prop_map(Step::Open),
        3 => (proptest::sample::select(INSTANCES.to_vec()), proptest::sample::select(STATES.to_vec()))
            .prop_map(|(i, s)| Step::Report(i, s)),
        1 => Just(Step::Dismiss),
    ]
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(32))]

    /// The open thread's provider problem shows until dismissed, and a
    /// different one shows again.
    #[test]
    fn the_open_threads_provider_problem_shows_until_dismissed(steps in proptest::collection::vec(step(), 1..24)) {
        let mut sut = Sut::new();
        let mut model = Model::default();
        for step in &steps {
            match step {
                Step::Open(thread) => {
                    model.open = *thread;
                    match thread {
                        Some(thread) => sut.hub.dispatch("thread.open", json!({"key": format!("env-1:{thread}")})),
                        None => sut.hub.dispatch("settings.navigate", json!({"to": "/settings/general"})),
                    }
                }
                Step::Report(instance, state) => {
                    model.states.insert(instance, *state);
                    sut.providers.insert(instance, *state);
                    sut.send();
                }
                Step::Dismiss => {
                    if let (Some(thread), Some(_)) = (model.open, model.shown()) {
                        let instance = instance_of(thread);
                        model.dismissed.insert((instance, model.state_of(instance)));
                    }
                    sut.hub.dispatch("providerNotice.dismiss", json!({}));
                }
            }
            check(&model, &sut)?;
        }
    }
}
