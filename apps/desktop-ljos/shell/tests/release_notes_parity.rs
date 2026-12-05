//! What a GitHub release's body becomes in the update button's release
//! notes (mobile-qt's tst_ReleaseNotes, upstream releaseNotes.ts).

use hal_c2_shell::desktop_update::{NoteSource, ReleaseNote, normalize_release_notes};

const NIGHTLY: &str = "nightly";

fn nightly(day: u32) -> String {
    format!("1.4.0-nightly.202609{day:02}.1")
}

fn source(version: String, note: &str) -> NoteSource {
    NoteSource {
        version,
        note: note.to_owned(),
    }
}

fn only(note: &str) -> ReleaseNote {
    normalize_release_notes(&[source(nightly(1), note)], NIGHTLY)
        .release_notes
        .into_iter()
        .next()
        .unwrap_or_default()
}

#[test]
fn changes_are_plain_text_with_links_as_their_words() {
    let note = only(
        "* **Faster** threads by @maria in [#12](https://github.com/hal-c2/hal-c2/pull/12)\n\
         - Fix the sidebar\n\
         1. Numbered change\n",
    );
    assert_eq!(
        note.items,
        [
            "Numbered change",
            "Fix the sidebar",
            "Faster threads by @maria in #12"
        ]
    );
    assert_eq!(note.total_items, 3);
}

#[test]
fn github_boilerplate_is_left_out() {
    let note = only(
        "## What's Changed\n\
         * Fix the sidebar\n\
         Compare: https://github.com/hal-c2/hal-c2/compare/a...b\n\
         ## New Contributors\n\
         * @maria made their first contribution\n\
         **Full Changelog**: https://github.com/hal-c2/hal-c2/compare/v1...v2\n",
    );
    assert_eq!(note.items, ["Fix the sidebar"]);
}

#[test]
fn a_long_change_is_cut_at_220_characters() {
    let note = only(&format!("- {}", "a".repeat(240)));
    assert_eq!(note.items[0], format!("{}...", "a".repeat(217)));
}

#[test]
fn the_last_eight_changes_are_kept_newest_first() {
    let lines: Vec<String> = (1..=10).map(|i| format!("- Change {i}")).collect();
    let note = only(&lines.join("\n"));
    assert_eq!(note.total_items, 10);
    assert_eq!(note.items.len(), 8);
    assert_eq!(note.items.first().map(String::as_str), Some("Change 10"));
    assert_eq!(note.items.last().map(String::as_str), Some("Change 3"));
}

#[test]
fn releases_with_nothing_to_list_and_other_tracks_are_left_out() {
    let notes = normalize_release_notes(
        &[
            source(nightly(3), "- Third"),
            source("1.4.0-preview.1".into(), "- Preview"),
            source(nightly(2), "## What's Changed\n"),
        ],
        NIGHTLY,
    );
    assert_eq!(notes.release_notes.len(), 1);
    assert_eq!(notes.release_notes[0].version, nightly(3));
    assert_eq!(notes.omitted_release_count, 0);
}

#[test]
fn at_most_six_releases_are_shown_and_the_rest_counted() {
    let sources: Vec<NoteSource> = (1..=10)
        .rev()
        .map(|day| source(nightly(day), &format!("- Change on {day}")))
        .collect();
    let notes = normalize_release_notes(&sources, NIGHTLY);
    assert_eq!(notes.release_notes.len(), 6);
    assert_eq!(notes.release_notes[0].version, nightly(10));
    assert_eq!(notes.omitted_release_count, 4);
}
