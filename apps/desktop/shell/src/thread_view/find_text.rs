//! Text compared as the MC's find in thread compares it (`HalC2.ThreadFind`
//! and its `TextFold`): any case, without accents, curly apostrophes as
//! straight ones and every run of whitespace as one space. The MC says which
//! match of a message it is; [`matches`] says where that is in the text drawn.
//! What the drawing added comes as a combining grapheme joiner
//! (`js/findText.js`), which folds away as an accent does.

use unicode_general_category::{GeneralCategory, get_general_category};
use unicode_normalization::char::decompose_canonical;

/// `text` folded, and for each folded char the UTF-16 units of `text` it is.
fn fold(text: &str) -> (Vec<char>, Vec<(usize, usize)>) {
    let mut chars: Vec<char> = Vec::new();
    let mut spans: Vec<(usize, usize)> = Vec::new();
    let mut at = 0;
    for c in text.chars() {
        let end = at + c.len_utf16();
        let first = chars.len();
        decompose_canonical(c, |part| {
            if get_general_category(part) == GeneralCategory::NonspacingMark {
                return;
            }
            for lower in part.to_lowercase() {
                let lower = match lower {
                    '’' | '‘' | 'ʼ' => '\'',
                    c if c.is_whitespace() => ' ',
                    c => c,
                };
                if lower == ' ' && chars.last() == Some(&' ') {
                    if let Some(span) = spans.last_mut() {
                        span.1 = end;
                    }
                } else {
                    chars.push(lower);
                    spans.push((at, end));
                }
            }
        });
        // An accent written on its own belongs to the letter before it.
        if chars.len() == first
            && get_general_category(c) == GeneralCategory::NonspacingMark
            && let Some(span) = spans.last_mut()
        {
            span.1 = end;
        }
        at = end;
    }
    (chars, spans)
}

/// What a query is compared as; empty when there is nothing to look for.
pub fn comparable(query: &str) -> String {
    fold(query).0.iter().collect::<String>().trim().to_owned()
}

/// Where `query` is in `text`, in order and without overlaps: the UTF-16
/// offset and length of each, as QML counts a text.
pub fn matches(text: &str, query: &str) -> Vec<(usize, usize)> {
    let query: Vec<char> = comparable(query).chars().collect();
    if query.is_empty() {
        return Vec::new();
    }
    let (chars, spans) = fold(text);
    let mut found = Vec::new();
    let mut at = 0;
    while at + query.len() <= chars.len() {
        if chars[at..at + query.len()] == query[..] {
            let (start, end) = (spans[at].0, spans[at + query.len() - 1].1);
            found.push((start, end - start));
            at += query.len();
        } else {
            at += 1;
        }
    }
    found
}

#[cfg(test)]
mod tests {
    use super::*;

    fn found(text: &str, query: &str) -> Vec<String> {
        let units: Vec<u16> = text.encode_utf16().collect();
        matches(text, query)
            .into_iter()
            .map(|(at, length)| String::from_utf16(&units[at..at + length]).unwrap())
            .collect()
    }

    #[test]
    fn case_accents_and_apostrophes_compare_alike() {
        assert_eq!(
            found("Café CAFE cafe\u{301}!", "cafe"),
            ["Café", "CAFE", "cafe\u{301}"]
        );
        assert_eq!(found("部署 John’s service", "部署 John's"), ["部署 John’s"]);
        assert_eq!(found("John's", "john‘s"), ["John's"]);
    }

    #[test]
    fn whitespace_is_one_space_and_matches_do_not_overlap() {
        assert_eq!(found("one \n\t two", " one two "), ["one \n\t two"]);
        assert_eq!(found("aaaa", "aa"), ["aa", "aa"]);
        assert_eq!(found("deploy\u{2029}now", "deploy now").len(), 1);
    }

    #[test]
    fn places_are_utf16_and_skip_what_the_drawing_added() {
        assert_eq!(matches("🚀🚀 go", "go"), [(5, 2)]);
        assert_eq!(found("run a-\u{34f}b", "a-b"), ["a-\u{34f}b"]);
    }

    /// One the drawing added is seen through; one the message has is a letter
    /// of it, as to the MC.
    #[test]
    fn a_word_joiner_of_the_message_counts() {
        assert_eq!(matches("ta\u{2060}x tax", "tax"), [(5, 3)]);
        assert_eq!(found("ta\u{2060}x tax", "ta\u{2060}x"), ["ta\u{2060}x"]);
        assert_eq!(
            found("a-\u{34f}b a-\u{2060}b a-\u{34f}\u{2060}b", "a-b"),
            ["a-\u{34f}b"]
        );
    }

    #[test]
    fn nothing_to_look_for_finds_nothing() {
        for query in ["", "  ", "\u{301}"] {
            assert_eq!(comparable(query), "");
            assert!(matches("text", query).is_empty());
        }
        assert!(matches("", "text").is_empty());
    }
}
