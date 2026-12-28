//! Text arriving from outside the composer (a paste, dictation, a plugin)
//! over the real brick, as a property: whatever line endings its source
//! used, every character reaches the draft in order and reads as new lines,
//! and the caret lands right after it, so what the user types next follows
//! the paste. Upstream #27280.

use ljos::keys::{KeyEvent, key};
use ljos::prelude::{ObjectId, Value};
use proptest::prelude::*;
use proptest::test_runner::{Config, TestCaseError, TestRunner};

use crate::composer::on_threads;
use crate::composer_brick::{input, probe};
use crate::{Hub, Window};

/// A piece of what a paste carries: plain text, the punctuation markdown
/// reads, each of the three line endings, and characters that are not one
/// UTF-16 unit each.
fn fragment() -> impl Strategy<Value = &'static str> {
    prop_oneof![
        6 => prop::sample::select(vec!["a", "b", "z", " ", "1", "/", ".", "-"]),
        3 => prop::sample::select(vec!["**", "__", "_", "`", "[", "]", "\\"]),
        4 => prop::sample::select(vec!["\r\n", "\r", "\n"]),
        2 => prop::sample::select(vec!["á", "日", "😀"]),
    ]
}

fn pasted() -> impl Strategy<Value = String> {
    prop::collection::vec(fragment(), 1..24).prop_map(|parts| parts.concat())
}

/// The text the draft must hold: every character of it, with each ending
/// read as one new line.
fn as_lines(text: &str) -> String {
    text.replace("\r\n", "\n").replace('\r', "\n")
}

fn shown(hub: &Hub, field: ObjectId) -> String {
    hub.engine
        .to_js_string(&hub.engine.read_by_name(field, "text"))
        .to_string()
}

/// `before` with the caret at `at`, then `paste` arriving there.
fn pasting(
    hub: &Hub,
    window: &Window,
    at: (ObjectId, ObjectId),
    (before, caret, paste): (&str, usize, &str),
) -> Result<(), TestCaseError> {
    let (composer, field) = at;
    let write = |name: &str, value: Value| {
        hub.engine
            .write_by_name(field, name, value)
            .map_err(|e| TestCaseError::fail(format!("{name}: {e:?}")))
    };
    write("text", Value::from(before))?;
    write("cursorPosition", Value::from(caret as i32))?;
    hub.advance(0);

    let took = crate::common::call(&hub.engine, composer, "insertText", &[Value::from(paste)]);
    hub.advance(0);
    prop_assert_eq!(took, Value::Bool(true), "the composer takes {:?}", paste);

    let lines = as_lines(paste);
    let whole = format!("{}{}{}", &before[..caret], lines, &before[caret..]);
    let draft = shown(hub, field);
    prop_assert_eq!(
        &draft,
        &whole,
        "pasting {:?} into {:?} at {}",
        paste,
        before,
        caret
    );
    prop_assert!(
        !draft.contains('\r'),
        "a carriage return stayed in {:?}",
        draft
    );

    // Where the caret is is what the next character typed shows.
    window.key(&KeyEvent::press(key::A).with_text("X"));
    hub.advance(0);
    prop_assert_eq!(
        shown(hub, field),
        format!("{}{}X{}", &before[..caret], lines, &before[caret..]),
        "typing after {:?}",
        paste
    );
    Ok(())
}

/// Every character of a paste reaches the draft, and the caret follows it.
#[test]
fn a_paste_reaches_the_draft_whole_with_the_caret_after_it() {
    let hub = on_threads(&["t1"]);
    let (root, window) = probe(&hub);
    let field = input(&hub, root);
    let composer = match hub.engine.read_by_name(root, "composer") {
        Value::Object(o) => o,
        other => panic!("the composer: {other:?}"),
    };
    hub.engine
        .invoke_by_name(field, "forceActiveFocus", &[])
        .expect("the keyboard is in the draft");
    // One brick for every case: compiling the checkout's QML is the slow
    // part, and each case sets the draft and the caret it starts from.
    // Driving the runner by hand means proptest cannot tell which source file
    // to keep a failing case in, so it is not asked to keep one.
    let mut runner = TestRunner::new(Config {
        cases: 64,
        failure_persistence: None,
        ..Config::default()
    });
    runner
        .run(
            &("[a-z ]{0,12}", any::<prop::sample::Index>(), pasted()),
            |(before, index, paste)| {
                let caret = index.index(before.len() + 1);
                pasting(&hub, &window, (composer, field), (&before, caret, &paste))
            },
        )
        .expect("a paste keeps its characters and leaves the caret after them");
}
