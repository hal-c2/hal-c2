//! tst_CodeHighlighterProp.cpp and tst_CodeHighlighterRegression.cpp, as
//! far as they apply to the Ljós highlighter (mobile-qt retirement,
//! hal-c2#2072). A `Reader` is the highlighter of one code block: text
//! written onto its end (as a reply streams) or put in its place, its
//! language, whether it is still being written, and the theme. The promise
//! (features/timeline/markdown.feature): the block shows the colours a
//! fresh read of its finished lines would give; a line being written waits,
//! a line already read stays coloured, and a language with no syntax stays
//! plain. What the Qt one also held (a background read, its cache, the
//! `reading` and `coloured` signals) has no counterpart: Ljós asks for spans
//! as it paints, so there is nothing to wait for.

use proptest::prelude::*;

use super::{Reader, Syntax, Theme};
use ljos::item::HighlightSpan;

const LANGUAGES: [&str; 4] = ["ts", "elixir", "qml", "nope"];
const PIECES: [&str; 11] = [
    "const x = 1;\n",
    "defmodule A do\n",
    "  def f, do: :ok\n",
    "end\n",
    "\"str",
    "ing\"\n",
    "// note é😀",
    "\n",
    "import QtQuick\n",
    "Item { id: x }\n",
    "let",
];

fn syntax(language: &str) -> Option<Syntax> {
    Syntax::for_language(language)
}

fn theme(dark: bool) -> Theme {
    if dark { Theme::Dark } else { Theme::Light }
}

/// What a read of `text` at once gives, nothing for a language with no
/// syntax.
fn fresh(language: &str, text: &str, dark: bool) -> Vec<HighlightSpan> {
    syntax(language).map_or_else(Vec::new, |s| Reader::new(s, theme(dark), false).spans(text))
}

#[derive(Clone, Debug)]
enum Op {
    Write(usize),
    Replace(Vec<usize>),
    Language(usize),
    Streaming(bool),
    ThemeSwitch,
    /// The block scrolled away and back: another highlighter on the same
    /// code, which reads it whole.
    Recreate,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        4 => (0..PIECES.len()).prop_map(Op::Write),
        2 => proptest::collection::vec(0..PIECES.len(), 0..4).prop_map(Op::Replace),
        1 => (0..LANGUAGES.len()).prop_map(Op::Language),
        2 => any::<bool>().prop_map(Op::Streaming),
        1 => Just(Op::ThemeSwitch),
        1 => Just(Op::Recreate),
    ]
}

/// The finished lines, or all of the text once it is not being written.
fn target(text: &str, streaming: bool) -> &str {
    if streaming {
        &text[..text.rfind('\n').map_or(0, |at| at + 1)]
    } else {
        text
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 128, ..ProptestConfig::default() })]

    /// However a block's text grows or is replaced, and whatever else of it
    /// changes, its colours are those of a fresh read of its finished lines.
    #[test]
    fn a_code_block_shows_its_finished_lines_coloured_as_a_fresh_read(
        ops in proptest::collection::vec(op(), 1..40)
    ) {
        let mut text = String::new();
        let mut language = "ts";
        let mut streaming = false;
        let mut dark = true;
        let mut reader = syntax(language).map(|s| Reader::new(s, theme(dark), streaming));
        for op in ops {
            let mut renew = false;
            match op {
                Op::Write(piece) => text.push_str(PIECES[piece]),
                Op::Replace(pieces) => text = pieces.iter().map(|&p| PIECES[p]).collect(),
                Op::Language(l) => {
                    renew = LANGUAGES[l] != language;
                    language = LANGUAGES[l];
                }
                Op::Streaming(s) => {
                    renew = true;
                    streaming = s;
                }
                Op::ThemeSwitch => {
                    renew = true;
                    dark = !dark;
                }
                Op::Recreate => renew = true,
            }
            if renew {
                reader = syntax(language).map(|s| Reader::new(s, theme(dark), streaming));
            }
            let shown = reader.as_mut().map_or_else(Vec::new, |r| r.spans(&text));
            prop_assert_eq!(shown, fresh(language, target(&text, streaming), dark));
        }
    }
}

#[test]
fn a_theme_is_the_colours_of_its_own() {
    let text = "const x = 1;\n";
    let dark = Reader::new(Syntax::for_language("ts").unwrap(), Theme::Dark, false).spans(text);
    let light = Reader::new(Syntax::for_language("ts").unwrap(), Theme::Light, false).spans(text);
    assert!(!dark.is_empty() && dark.len() == light.len());
    assert_ne!(dark, light);
}

#[test]
fn a_line_being_written_waits() {
    let mut writing = Reader::new(Syntax::for_language("ts").unwrap(), Theme::Dark, true);
    assert!(writing.spans("const").is_empty());
    let mut done = Reader::new(Syntax::for_language("ts").unwrap(), Theme::Dark, false);
    assert!(!done.spans("const").is_empty());
}

#[test]
fn an_unknown_language_stays_plain() {
    assert!(Syntax::for_language("no-such-language").is_none());
}

#[test]
fn files_are_known_by_their_names() {
    let syntax = Syntax::for_path("lib/a.ex").expect("Elixir by its name");
    let spans = Reader::new(syntax, Theme::Dark, false).spans("defmodule A do\nend\n");
    assert!(!spans.is_empty());
}

#[test]
fn emptied_for_good_it_is_plain_and_forgets_what_it_read() {
    // tst_CodeHighlighterRegression: plainOnceEmptied,
    // forgetsWhatWasReadOnceEmptied, stillColouredWhenItsTextIsSetAgainWithMore.
    let mut reader = Reader::new(Syntax::for_language("ts").unwrap(), Theme::Dark, true);
    assert!(!reader.spans("const a = 1;\n").is_empty());
    assert!(reader.spans("").is_empty());
    // Written again while streaming, the unfinished line waits.
    assert!(reader.spans("let").is_empty());
    // A text set again with more stays coloured from its start.
    let grown = reader.spans("const a = 1;\nconst b = 2;\n");
    assert!(grown.iter().any(|s| s.range.start == 0));
}
