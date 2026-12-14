//! Cases from mobile-qt's tst_ComposerRegression.cpp that had no Rust test:
//! the picker's own "Ultrathink:" prefix, a slash word in a sentence, the
//! skill label typed toward, and a queued message's attachments.

use hal_c2_shell::composer_model::{
    Trigger, instances, queued, slash_items, trigger, ultrathink_in_words,
};
use hal_c2_shell::thread_view::summary::Obj;
use serde_json::{Value, json};

fn obj(value: Value) -> Obj {
    value.as_object().cloned().unwrap_or_default()
}

fn slash(query: &str, start: usize, end: usize, mid_line: bool) -> Trigger {
    Trigger {
        kind: "slash-command".into(),
        query: query.into(),
        start,
        end,
        mid_line,
    }
}

// Only the picker's capitalised prefix is its; any other is the user's word.
#[test]
fn a_typed_lowercase_ultrathink_prefix_is_the_users_word() {
    assert!(ultrathink_in_words("ultrathink: design the cache"));
    assert!(!ultrathink_in_words("Ultrathink:\ndesign the cache"));
    assert!(ultrathink_in_words(
        "Ultrathink:\nplease ultrathink about it"
    ));
}

// "summarise /thread" must not open a menu whose Enter takes /model.
#[test]
fn a_slash_word_in_a_sentence_that_starts_no_name_is_prose() {
    let thread = slash("thread", 10, 17, true);
    assert!(slash_items(None, &thread, true, true, false).is_empty());
    let line_start = slash("thread", 0, 7, false);
    assert!(!slash_items(None, &line_start, true, true, false).is_empty());
    assert_eq!(
        slash_items(None, &slash("pl", 4, 7, true), true, true, false).len(),
        1
    );
    let spaced = trigger("  /compact", 10).expect("a trigger");
    assert_eq!((spaced.start, spaced.mid_line), (0, false));
}

#[test]
fn a_slash_word_typed_toward_the_skill_label_keeps_the_menu_open() {
    let claude = instances(&[json!({
        "instanceId": "claudeAgent", "driver": "claudeAgent", "enabled": true,
        "skills": [{"name": "review", "enabled": true}],
    })])
    .remove(0);
    for word in ["ski", "skill", "skill:", "skill:rev"] {
        let t = slash(word, 10, 11 + word.len(), true);
        let offers = slash_items(Some(&claude), &t, true, true, false)
            .iter()
            .any(|s| s.label == "/skill:review");
        assert!(offers, "{word}");
    }
    // Too short to be heading for the label: "/s" ends a sentence.
    for word in ["s", "sk"] {
        let t = slash(word, 10, 11 + word.len(), true);
        assert!(
            slash_items(Some(&claude), &t, true, true, false).is_empty(),
            "{word}"
        );
    }
    let other = slash("skx", 10, 14, true);
    assert!(slash_items(Some(&claude), &other, true, true, false).is_empty());
}

#[test]
fn a_queued_row_carries_its_attachments() {
    let run = obj(
        json!({"id": "run-a", "status": "queued", "queuePosition": 0,
                         "userMessageId": "message:a"}),
    );
    let message = obj(json!({"id": "message:a", "text": "", "attachments": [
        {"id": "shot", "type": "image", "name": "shot.png", "mimeType": "image/png"},
        {"id": "notes", "type": "file", "name": "notes.md", "mimeType": "text/markdown"},
    ]}));
    let listed = queued([&run], |id| (id == "message:a").then_some(&message));
    assert_eq!(listed.queue.len(), 1);
    let row = &listed.queue[0];
    assert_eq!(row["messageId"], "message:a");
    let shown = row["attachments"].as_array().expect("attachments");
    assert_eq!(shown.len(), 2);
    assert_eq!(shown[0]["kind"], "image");
    assert_eq!(shown[1]["kind"], "file");
    assert_eq!(shown[1]["name"], "notes.md");
}
