//! The store with a saved environment's link beside the shell's own client
//! (desktop-qt's ShellStore::addLink), in any order of either client's
//! snapshots, a link's refusal, and the link coming and going: each client's
//! snapshot speaks only for the MCs it listed, a link's refusal is never the
//! shell's problem, and the route goes to the link that serves an
//! environment. And with a member both clients list: removing the link, or
//! a snapshot that stops listing it, leaves it to the other client with its
//! rows and version.

use std::collections::{BTreeMap, BTreeSet};

use hal_c2_shell::mc::Frame;
use hal_c2_shell::store::{Client, ShellStore};
use proptest::prelude::*;
use serde_json::{Value, json};

const AT: &str = "2026-09-23T09:00:00Z";
const THREADS: &[&str] = &["t1", "t2", "t3"];

#[derive(Clone, Debug)]
enum Op {
    /// The shell's own snapshot: env-a's MC with the threads of the mask, or
    /// no MC at all.
    Own(Option<u8>),
    /// Studio's link's snapshot, while linked.
    Link(Option<u8>),
    /// Studio refuses its link.
    LinkError,
    AddLink,
    RemoveLink {
        forget: bool,
    },
}

fn op() -> impl Strategy<Value = Op> {
    let mask = prop::option::weighted(0.8, 0u8..8);
    prop_oneof![
        3 => mask.clone().prop_map(Op::Own),
        3 => mask.prop_map(Op::Link),
        1 => Just(Op::LinkError),
        2 => Just(Op::AddLink),
        2 => any::<bool>().prop_map(|forget| Op::RemoveLink { forget }),
    ]
}

fn threads(mask: u8) -> Vec<&'static str> {
    THREADS
        .iter()
        .enumerate()
        .filter(|(i, _)| mask & (1 << i) != 0)
        .map(|(_, t)| *t)
        .collect()
}

fn snapshot(mc: &str, environment: &str, mask: Option<u8>, rev: i64) -> Frame {
    let (mcs, rows): (Vec<Value>, Vec<Value>) = match mask {
        None => (Vec::new(), Vec::new()),
        Some(mask) => (
            vec![json!({"mc": mc, "online": true, "epoch": "e1", "rev": rev,
                        "environment": {"environmentId": environment, "label": environment}})],
            threads(mask)
                .into_iter()
                .map(|t| {
                    json!([mc, t, "thread",
                           {"id": t, "projectId": "p1", "title": t, "createdAt": AT, "updatedAt": AT}])
                })
                .collect(),
        ),
    };
    json!({"t": "shell", "mcs": mcs, "rows": rows})
        .as_object()
        .cloned()
        .unwrap()
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Owner {
    Own,
    Link,
    Nobody,
}

/// What the store should hold.
#[derive(Debug, Default)]
struct Model {
    own: Option<u8>,
    studio: Option<(u8, Owner)>,
    linked: bool,
    snapshots: u64,
}

impl Model {
    /// Whether `client`'s snapshot speaks for studio's MC (answers_for).
    fn speaks_for_studio(&self, client: Owner) -> bool {
        match self.studio {
            Some((_, Owner::Nobody)) if self.linked => client == Owner::Link,
            Some((_, Owner::Nobody)) => client == Owner::Own,
            Some((_, owner)) => owner == client,
            None => false,
        }
    }

    fn keys(&self) -> Vec<String> {
        let mut keys: Vec<String> = self
            .own
            .map(threads)
            .unwrap_or_default()
            .into_iter()
            .map(|t| format!("env-a:{t}"))
            .chain(
                self.studio
                    .map(|(mask, _)| threads(mask))
                    .unwrap_or_default()
                    .into_iter()
                    .map(|t| format!("studio:{t}")),
            )
            .collect();
        keys.sort();
        keys
    }

    fn link_serving(&self) -> Option<String> {
        match self.studio {
            Some((_, Owner::Link)) => Some("studio".into()),
            Some(_) => None,
            None => self.linked.then(|| "studio".into()),
        }
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(256))]

    #[test]
    fn each_client_speaks_for_its_own(ops in prop::collection::vec(op(), 1..40)) {
        let mut store = ShellStore::default();
        let mut model = Model::default();
        let studio = Client::Link("studio".into());
        for (rev, op) in ops.iter().enumerate() {
            let rev = rev as i64 + 1;
            match *op {
                Op::Own(mask) => {
                    store.apply(&snapshot("mc-a", "env-a", mask, rev));
                    model.own = mask;
                    if model.speaks_for_studio(Owner::Own) {
                        model.studio = None;
                    }
                    model.snapshots += 1;
                }
                Op::Link(mask) => {
                    if !model.linked {
                        continue;
                    }
                    store.apply_from(&snapshot("mc-s", "studio", mask, rev), &studio);
                    match mask {
                        Some(mask) => model.studio = Some((mask, Owner::Link)),
                        None if model.speaks_for_studio(Owner::Link) => model.studio = None,
                        None => {}
                    }
                }
                Op::LinkError => {
                    let refusal = json!({"t": "error", "reason": "refused"});
                    prop_assert!(!store.apply_from(refusal.as_object().unwrap(), &studio));
                }
                Op::AddLink => {
                    prop_assert_eq!(store.add_link("studio"), !model.linked);
                    model.linked = true;
                }
                Op::RemoveLink { forget } => {
                    store.remove_link("studio", forget);
                    if model.linked {
                        model.linked = false;
                        if let Some((mask, Owner::Link | Owner::Nobody)) = model.studio {
                            model.studio = (!forget).then_some((mask, Owner::Nobody));
                        }
                    }
                }
            }
            prop_assert_eq!(store.threads().iter().map(|t| t.key()).collect::<std::collections::BTreeSet<_>>(),
                            model.keys().into_iter().collect::<std::collections::BTreeSet<_>>(),
                            "after {:?}", op);
            prop_assert_eq!(store.link_serving("studio"), model.link_serving(), "after {:?}", op);
            prop_assert_eq!(store.link_serving("env-a"), None);
            prop_assert_eq!(store.link_of("mc-a"), None);
            prop_assert!(store.problem().is_empty());
            prop_assert_eq!(store.snapshots(), model.snapshots);
            prop_assert_eq!(store.links().contains("studio"), model.linked);
        }
    }
}

// A member both clients may list (#1756): `mc-c` serves the saved
// environment env-c, whose link is the second client, and `mc-a` serves
// env-a. Either client's MC may list either member; the MCs send live rows to
// every client that lists them, and a reconnect is sent only what changed
// since its `have`.

const MEMBERS: &[(&str, &str)] = &[("mc-a", "env-a"), ("mc-c", "env-c")];

#[derive(Clone, Debug)]
enum Shared {
    /// The client's MC lists the members of the mask: its full snapshot.
    Snapshot {
        link: bool,
        mask: u8,
    },
    /// A thread changes on a member, and every client listing it hears.
    Change {
        mc: usize,
        thread: usize,
        live: bool,
    },
    /// The client resubscribes with its `have`.
    Reconnect {
        link: bool,
    },
    AddLink,
    RemoveLink {
        forget: bool,
    },
}

fn shared() -> impl Strategy<Value = Shared> {
    prop_oneof![
        3 => (any::<bool>(), 0u8..4).prop_map(|(link, mask)| Shared::Snapshot { link, mask }),
        4 => (0..MEMBERS.len(), 0..THREADS.len(), prop::bool::weighted(0.8))
            .prop_map(|(mc, thread, live)| Shared::Change { mc, thread, live }),
        2 => any::<bool>().prop_map(|link| Shared::Reconnect { link }),
        2 => Just(Shared::AddLink),
        2 => any::<bool>().prop_map(|forget| Shared::RemoveLink { forget }),
    ]
}

/// A member as its MC has it: each change of a thread at its version.
#[derive(Clone, Debug, Default)]
struct Member {
    rev: i64,
    history: Vec<(i64, usize, bool)>,
}

impl Member {
    /// Each thread's last change up to `rev`: its version and whether it lives.
    fn at(&self, rev: i64) -> BTreeMap<usize, (i64, bool)> {
        let mut threads = BTreeMap::new();
        for &(at, thread, live) in self.history.iter().filter(|(at, ..)| *at <= rev) {
            threads.insert(thread, (at, live));
        }
        threads
    }

    fn live(&self, rev: i64) -> BTreeSet<&'static str> {
        self.at(rev)
            .into_iter()
            .filter(|(_, (_, live))| *live)
            .map(|(thread, _)| THREADS[thread])
            .collect()
    }
}

fn thread_row(id: &str, live: bool) -> Value {
    if live {
        json!({"id": id, "projectId": "p1", "title": id, "createdAt": AT, "updatedAt": AT})
    } else {
        json!({})
    }
}

/// `client`'s snapshot of the members in `mask`, sent only what changed since
/// `have` for a member it holds at a version.
fn member_snapshot(members: &[Member], mask: u8, have: &Value) -> Frame {
    let mut mcs = Vec::new();
    let mut rows = Vec::new();
    for (i, (mc, environment)) in MEMBERS.iter().enumerate() {
        if mask & (1 << i) == 0 {
            continue;
        }
        let member = &members[i];
        let since = have
            .get(*mc)
            .and_then(|v| v.get(1))
            .and_then(Value::as_i64)
            .filter(|rev| have[*mc][0] == "e" && *rev <= member.rev);
        mcs.push(
            json!({"mc": mc, "online": true, "epoch": "e", "rev": member.rev,
                        "reset": since.is_none(),
                        "environment": {"environmentId": environment, "label": environment}}),
        );
        for (thread, (at, live)) in member.at(member.rev) {
            if since.is_none_or(|since| at > since) && (live || since.is_some()) {
                rows.push(json!([
                    mc,
                    THREADS[thread],
                    "thread",
                    thread_row(THREADS[thread], live)
                ]));
            }
        }
    }
    json!({"t": "shell", "mcs": mcs, "rows": rows})
        .as_object()
        .cloned()
        .unwrap()
}

fn shown(store: &ShellStore, environment: &str) -> BTreeSet<String> {
    store
        .threads()
        .iter()
        .filter_map(|t| {
            t.key()
                .strip_prefix(&format!("{environment}:"))
                .map(str::to_owned)
        })
        .collect()
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(512))]

    /// A member any remaining client lists keeps its rows, and no client's
    /// `have` claims a version whose rows the store does not hold.
    #[test]
    fn a_member_another_client_lists_keeps_its_rows(ops in prop::collection::vec(shared(), 1..40)) {
        let mut store = ShellStore::default();
        let mut members = vec![Member::default(); MEMBERS.len()];
        // What each client's MC lists, as of its last snapshot; the link's
        // only while linked.
        let mut own = 0u8;
        let mut link: Option<u8> = None;
        let studio = Client::Link("env-c".into());
        for op in &ops {
            match *op {
                Shared::Snapshot { link: false, mask } => {
                    store.apply(&member_snapshot(&members, mask, &json!({})));
                    own = mask;
                }
                Shared::Snapshot { link: true, mask } => {
                    if link.is_none() {
                        continue;
                    }
                    store.apply_from(&member_snapshot(&members, mask, &json!({})), &studio);
                    link = Some(mask);
                }
                Shared::Change { mc, thread, live } => {
                    let member = &mut members[mc];
                    member.rev += 1;
                    member.history.push((member.rev, thread, live));
                    let frame = json!({"t": "shell.rows", "mc": MEMBERS[mc].0, "epoch": "e",
                                       "rev": member.rev,
                                       "rows": [[THREADS[thread], "thread", thread_row(THREADS[thread], live)]]});
                    let frame = frame.as_object().unwrap();
                    if own & (1 << mc) != 0 {
                        store.apply(frame);
                    }
                    if link.is_some_and(|mask| mask & (1 << mc) != 0) {
                        store.apply_from(frame, &studio);
                    }
                }
                Shared::Reconnect { link: false } => {
                    store.apply(&member_snapshot(&members, own, &store.have()));
                }
                Shared::Reconnect { link: true } => {
                    let Some(mask) = link else { continue };
                    let have = store.have_for(&studio);
                    store.apply_from(&member_snapshot(&members, mask, &have), &studio);
                }
                Shared::AddLink => {
                    if store.add_link("env-c") {
                        link = Some(0);
                    }
                }
                Shared::RemoveLink { forget } => {
                    store.remove_link("env-c", forget);
                    link = None;
                }
            }
            let listed = own | link.unwrap_or(0);
            for (i, (mc, environment)) in MEMBERS.iter().enumerate() {
                let member = &members[i];
                let expected: BTreeSet<String> =
                    member.live(member.rev).into_iter().map(str::to_owned).collect();
                if listed & (1 << i) != 0 {
                    prop_assert_eq!(&shown(&store, environment), &expected, "{} after {:?}", mc, op);
                }
                let mut clients = vec![Client::Own];
                if link.is_some() {
                    clients.push(studio.clone());
                }
                for client in &clients {
                    let have = store.have_for(client);
                    if let Some(rev) = have.get(*mc).and_then(|v| v.get(1)).and_then(Value::as_i64) {
                        let held: BTreeSet<String> =
                            member.live(rev).into_iter().map(str::to_owned).collect();
                        prop_assert_eq!(&shown(&store, environment), &held,
                                        "{:?} claims {} at {} after {:?}", client, mc, rev, op);
                    }
                }
            }
        }
    }
}
