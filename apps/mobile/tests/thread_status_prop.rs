//! The open thread's status line (`threadStatus`) as a state machine over
//! the thread shown, its connection, its conversation and the time that
//! passes: what the line says follows from how long, without a break, the
//! user has had this thread's connection or conversation on its way in
//! front of them. A failure this finds also gets a plain regression test.

use hal_c2_mobile::thread_status::{
    Conversation, FAILED_AFTER_MS, LOADING_AFTER_MS, Line, Link, Seen, ThreadStatus,
};
use proptest::prelude::*;

#[derive(Clone, Debug)]
enum Op {
    Open(&'static str),
    Link(Link),
    Conversation(Conversation),
    Compacting(bool),
    Wait(i64),
    /// Until the line said it would read differently.
    WaitUntilItChanges,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        1 => prop_oneof![Just(""), Just("env-1:t1"), Just("env-1:t2")].prop_map(Op::Open),
        4 => prop_oneof![
            Just(Link::Up),
            Just(Link::Connecting),
            Just(Link::Retrying),
            Just(Link::Offline),
            Just(Link::Unsupported),
            Just(Link::Refused),
        ]
        .prop_map(Op::Link),
        2 => prop_oneof![
            Just(Conversation::Live),
            Just(Conversation::Loading),
            Just(Conversation::CatchingUp),
        ]
        .prop_map(Op::Conversation),
        1 => any::<bool>().prop_map(Op::Compacting),
        3 => (0..FAILED_AFTER_MS + 500).prop_map(Op::Wait),
        2 => Just(Op::WaitUntilItChanges),
    ]
}

/// Since when, in one stretch up to the last look, the same thread was open
/// and `held`.
fn since(looks: &[(i64, Seen)], held: impl Fn(&Seen) -> bool) -> Option<i64> {
    let last = &looks.last()?.1;
    looks
        .iter()
        .rev()
        .take_while(|(_, seen)| seen.thread == last.thread && held(seen))
        .last()
        .map(|(at, _)| *at)
}

fn wanted(looks: &[(i64, Seen)]) -> (String, bool) {
    let (now, seen) = looks.last().expect("a look");
    let said = |text: &str, retry: bool| (text.to_owned(), retry);
    if seen.thread.is_empty() {
        return said("", false);
    }
    let trying = since(looks, |s| {
        matches!(s.link, Link::Connecting | Link::Retrying)
    });
    let waiting = since(looks, |s| {
        s.link == Link::Up && s.conversation != Conversation::Live
    });
    match seen.link {
        Link::Offline => said("You are offline", false),
        Link::Unsupported => said("Client not supported", true),
        Link::Refused => said("Failed to connect to My MacBook", true),
        Link::Retrying if trying.is_some_and(|at| now - at >= FAILED_AFTER_MS) => {
            said("Failed to connect. Retrying My MacBook...", true)
        }
        Link::Connecting | Link::Retrying => said("Reconnecting to My MacBook...", true),
        Link::Up => match waiting {
            Some(at) if now - at < LOADING_AFTER_MS => said("", false),
            Some(_) if seen.conversation == Conversation::Loading => {
                said("Loading messages...", false)
            }
            Some(_) => said("Syncing messages...", false),
            None if seen.compacting => said("Compacting…", false),
            None => said("", false),
        },
    }
}

proptest! {
    #[test]
    fn the_line_says_what_the_user_has_waited_for_in_this_thread(
        ops in prop::collection::vec(op(), 1..60),
    ) {
        let mut status = ThreadStatus::default();
        let mut seen = Seen { environment: "My MacBook".into(), ..Seen::default() };
        let mut now = 1_000;
        let mut looks: Vec<(i64, Seen)> = Vec::new();
        let mut line = Line::default();
        for op in ops {
            match op {
                Op::Open(thread) => seen.thread = thread.into(),
                Op::Link(link) => seen.link = link,
                Op::Conversation(conversation) => seen.conversation = conversation,
                Op::Compacting(on) => seen.compacting = on,
                Op::Wait(ms) => {
                    // Nothing changes before the time the line gave, so the
                    // controller need not look again until then.
                    let until = now + ms;
                    if let Some(at) = line.until.filter(|at| *at > now + 1 && *at - 1 <= until) {
                        let before = status.see(&seen, at - 1);
                        looks.push((at - 1, seen.clone()));
                        prop_assert_eq!(&before, &line, "changed before it said it would");
                    }
                    now = until;
                }
                Op::WaitUntilItChanges => {
                    let Some(at) = line.until else { continue };
                    now = at;
                    looks.push((now, seen.clone()));
                    let next = status.see(&seen, now);
                    prop_assert!(
                        next.text != line.text || seen.link == Link::Connecting,
                        "it still says {:?}", next
                    );
                    line = next;
                    prop_assert!(line.until.is_none_or(|at| at > now));
                    continue;
                }
            }
            looks.push((now, seen.clone()));
            line = status.see(&seen, now);
            prop_assert_eq!((line.text.clone(), line.retry), wanted(&looks));
            prop_assert!(line.until.is_none_or(|at| at > now), "it asks to look again at once");
        }
    }
}
