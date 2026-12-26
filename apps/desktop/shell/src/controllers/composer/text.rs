//! The composer's pure readings and writings of text: what a request is
//! titled, what a sent prompt can be recalled as, the links a send appends
//! for its excerpts, a stash entry's snippet. Lengths are UTF-16 units, as
//! desktop-qt's QString and QML's cursor count them.

use std::collections::{BTreeMap, HashSet};
use std::sync::LazyLock;

use regex::Regex;
use serde_json::json;

use super::kept::{Excerpt, StashEntry};
use crate::composer_model::{slice, utf16_len};
use crate::json::Json;
use crate::thread_view::summary::{Obj, text};

/// The prompt that has the provider implement a proposed plan.
pub const IMPLEMENT_PREFIX: &str = "PLEASE IMPLEMENT THIS PLAN:\n";
/// Why a request cannot be answered when its provider process has ended.
pub const PROVIDER_GONE: &str =
    "Provider process is gone — interrupt or restart the run to respond.";
/// How many prompts the stash keeps.
pub const MAX_STASH_ENTRIES: usize = 20;
/// What Claude's ultrathink choice puts at the start of a prompt.
pub const ULTRATHINK_PREFIX: &str = "Ultrathink:\n";
/// packages/contracts/src/assistantCitations.ts: the longest quote or
/// comment, and how much of the reply on either side a citation keeps.
pub const MAX_CITATION_LENGTH: usize = 8000;
pub const CITATION_CONTEXT_LENGTH: usize = 32;

/// packages/contracts/src/composerContext.ts: the most a context record holds
/// of a terminal's output, a note on a diff, the diff it is on, the language
/// the diff is in, and a name.
pub const MAX_TERMINAL_TEXT: usize = 64_000;
pub const MAX_REVIEW_TEXT: usize = 16_000;
pub const MAX_REVIEW_DIFF: usize = 32_000;
pub const MAX_FENCE_LANGUAGE: usize = 64;
pub const MAX_LABEL: usize = 200;

/// A number from a payload, which QML may send as a double.
pub fn number(value: &Json) -> f64 {
    match value {
        Json::Number(n) => n.as_f64().unwrap_or(0.0),
        Json::String(s) => s.trim().parse().unwrap_or(0.0),
        Json::Bool(b) => f64::from(u8::from(*b)),
        _ => 0.0,
    }
}

/// The first `n` UTF-16 units of `text` (QString::left).
pub fn left(text: &str, n: usize) -> &str {
    slice(text, 0, n)
}

/// The last `n` UTF-16 units of `text` (QString::right).
pub fn right(text: &str, n: usize) -> &str {
    let len = utf16_len(text);
    slice(text, len.saturating_sub(n), len)
}

/// What ends a text cut to fit its record (upstream's TRUNCATION_MARKER).
const TRUNCATED: &str = "\n… truncated …";

/// `text` cut to `max` units, the marker saying so among them, or None where it
/// fits.
pub fn truncated(text: &str, max: usize) -> Option<String> {
    (utf16_len(text) > max).then(|| {
        let start = left(text, max - utf16_len(TRUNCATED));
        format!("{start}{TRUNCATED}")
    })
}

/// `text` with each run of whitespace one space, trimmed (QString::simplified).
pub fn simplified(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// The title of an approval whose request names none, from its canonical
/// kind (`approval_kind` maps legacy request types to one).
pub fn approval_title(kind: &str) -> &'static str {
    match kind {
        "mcp-elicitation" => "App access approval",
        "command" => "Command approval",
        "file-read" => "File read approval",
        "permission" => "App permission approval",
        _ => "File change approval",
    }
}

/// Why a Full access thread still asked (an approval's `fullAccessOverride`),
/// in apps/tui/src/approvals.ts's words; empty for any other approval.
pub fn full_access_why(full_access_override: &str) -> &'static str {
    match full_access_override {
        "provider_check" => "Full access still asks: Claude's own safety check",
        "ask_rule" => "Full access still asks: your ask rule",
        _ => "",
    }
}

/// Whether the user could answer a question: either it offers options, or it
/// allows a custom answer (`allowCustomAnswer` defaults to `true`).
pub fn question_answerable(question: &Obj) -> bool {
    let has_options = question
        .get("options")
        .and_then(Json::as_array)
        .is_some_and(|options| !options.is_empty());
    let allows_custom = question
        .get("allowCustomAnswer")
        .and_then(Json::as_bool)
        .unwrap_or(true);
    has_options || allows_custom
}

/// What is offered when the provider names no options, the primary one first.
pub fn default_approval_options() -> Json {
    let option =
        |decision: &str, label: &str| json!({"decision": decision, "label": label, "warning": ""});
    json!([
        option("accept", "Approve"),
        option("acceptForSession", "Always allow this session"),
        option("decline", "Decline"),
        option("cancel", "Cancel"),
    ])
}

/// A respond failure that means the request is gone (the MC's, and the
/// providers' words apps/tui/src/staleRequest.ts lists): the request closes.
pub fn stale_request(error: &str) -> bool {
    let normalized = error.to_lowercase();
    ["no pending request", "stale pending", "unknown pending"]
        .iter()
        .any(|words| normalized.contains(words))
}

/// The turn items of a kind, in timeline order.
pub fn items_of<'a>(items: &'a BTreeMap<String, Obj>, kind: &str) -> Vec<&'a Obj> {
    let mut found: Vec<&Obj> = items.values().filter(|i| text(i, "type") == kind).collect();
    let ordinal = |item: &Obj| item.get("ordinal").map_or(0.0, number);
    found.sort_by(|a, b| ordinal(a).total_cmp(&ordinal(b)));
    found
}

/// A new thread's title: the prompt, else the first image, cut to 50.
pub fn launch_title(text: &str, first_image: &str) -> String {
    let mut seed = text.trim().to_owned();
    if seed.is_empty() {
        seed = if first_image.is_empty() {
            "New thread".into()
        } else {
            format!("Image: {first_image}")
        };
    }
    if utf16_len(&seed) > 50 {
        format!("{}...", left(&seed, 50))
    } else {
        seed
    }
}

/// What stands for the kept images: an image never changes in place, so its
/// target and id do. `targets` maps a key to its list of kept attachments.
pub fn images_signature(targets: &serde_json::Map<String, Json>) -> String {
    let mut signature = Vec::new();
    for (key, list) in targets {
        for image in list.as_array().into_iter().flatten() {
            let field = |name: &str| image.get(name).and_then(Json::as_str).unwrap_or("");
            signature.push(format!(
                "{key}/{}/{}{}",
                field("id"),
                field("remoteId"),
                field("upload")
            ));
        }
    }
    signature.join("\n")
}

/// The id of the newest of a thread's `message` entities the user sent (not
/// an agent or automation), leaving out `except`; empty for none.
pub fn newest_user_message(messages: &BTreeMap<String, Obj>, except: &HashSet<String>) -> String {
    let mut newest = "";
    let mut newest_at = "";
    for (key, message) in messages {
        let by = text(message, "createdBy");
        if except.contains(key)
            || text(message, "role") != "user"
            || (!by.is_empty() && by != "user")
        {
            continue;
        }
        // The MC's ISO times, to the millisecond, read in order as text.
        let at = text(message, "createdAt");
        if newest.is_empty() || at > newest_at || (at == newest_at && key.as_str() > newest) {
            newest = key;
            newest_at = at;
        }
    }
    newest.to_owned()
}

/// What the user typed of a sent message: without the Ultrathink prefix and
/// the context links a send appends; a plan the app asked to implement is
/// not a prompt.
pub fn recallable(prompt: &str) -> String {
    static CONTEXT_LINK: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r" ?\[[^\]]*\]\(hal-c2-context://[^)]*\)").unwrap());
    let prompt = prompt.trim();
    let prompt = prompt.strip_prefix(ULTRATHINK_PREFIX).unwrap_or(prompt);
    let prompt = CONTEXT_LINK.replace_all(prompt, "");
    let prompt = prompt.trim();
    if prompt.starts_with(IMPLEMENT_PREFIX.trim()) {
        String::new()
    } else {
        prompt.to_owned()
    }
}

/// QUrl::toPercentEncoding: all but `A-Za-z0-9-._~` as %XX of its UTF-8.
fn percent_encoded(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~') {
            out.push(char::from(byte));
        } else {
            out.push_str(&format!("%{byte:02X}"));
        }
    }
    out
}

/// `[Assistant quote](hal-c2-citation://v1/<environment>/<thread>/<message>?text=...)`.
pub fn citation_link(citation: &Obj) -> String {
    let path: Vec<String> = ["environmentId", "threadId", "messageId"]
        .iter()
        .map(|key| percent_encoded(text(citation, key)))
        .collect();
    let mut query = Vec::new();
    for key in ["text", "start", "end", "prefix", "suffix", "comment"] {
        let Some(value) = citation.get(key) else {
            continue;
        };
        let value = match value {
            Json::String(s) => s.clone(),
            other => (number(other) as i64).to_string(),
        };
        query.push(format!(
            "{key}={}",
            percent_encoded(&value).replace("%20", "+")
        ));
    }
    format!(
        "[Assistant quote](hal-c2-citation://v1/{}?{})",
        path.join("/"),
        query.join("&")
    )
}

/// A message as a list shows it: each quote of the agent's reply
/// ([`citation_link`]) as its words, and its comment after them.
pub fn quoted_plainly(message: &str) -> String {
    static LINK: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"\[Assistant quote\]\((?:hal-c2|t3)-citation://v1/[^\s)?]+\?([^\s)]+)\)")
            .unwrap()
    });
    if !message.contains("-citation://v1/") {
        return message.to_owned();
    }
    let shown = LINK.replace_all(message, |link: &regex::Captures| {
        let (mut quote, mut comment) = (String::new(), String::new());
        for (key, value) in url::form_urlencoded::parse(link[1].as_bytes()) {
            match &*key {
                "text" => quote = value.into_owned(),
                "comment" => comment = value.into_owned(),
                _ => {}
            }
        }
        if quote.is_empty() {
            link[0].to_owned()
        } else if comment.is_empty() {
            quote
        } else {
            format!("{quote} Comment: {comment}")
        }
    });
    shown.trim().to_owned()
}

/// The chip's and the record's name for a note: "src/cart.ts L10-12".
pub fn review_label(file_path: &str, first: i64, last: i64) -> String {
    if first == last {
        format!("{file_path} L{first}")
    } else {
        format!("{file_path} L{first}-{last}")
    }
}

/// A context link's label: no brackets, backslashes or line breaks, one
/// space between words, at most MAX_LABEL units.
fn link_label(label: &str) -> String {
    static UNSAFE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"[\[\]\\\r\n]").unwrap());
    let label = UNSAFE.replace_all(label, " ");
    left(&simplified(&label), MAX_LABEL).to_owned()
}

/// Each excerpt is an inline link in the message's text and a record in its
/// `context`; the MC swaps the links for the excerpts when it hands the
/// message to the provider. A quoted reply is only a link, which holds all
/// of it.
pub fn with_excerpts(message: &mut Obj, excerpts: &[Excerpt]) {
    if excerpts.is_empty() {
        return;
    }
    let mut links = Vec::new();
    let mut records = Vec::new();
    for excerpt in excerpts {
        if !excerpt.citation.is_empty() {
            links.push(citation_link(&excerpt.citation));
            continue;
        }
        if !excerpt.thread.is_empty() {
            // A thread carried as context: its link is already in the text
            // where it was chosen; the record says which thread it names.
            records.push(json!({
                "version": 1,
                "contextId": format!("thread_{}", excerpt.id),
                "kind": "thread",
                "environmentId": text(&excerpt.thread, "environmentId"),
                "threadId": text(&excerpt.thread, "threadId"),
                "title": left(text(&excerpt.thread, "title"), MAX_LABEL),
            }));
            continue;
        }
        if !excerpt.review.is_empty() {
            // reviewCommentRecord: the note with the file, the lines and their text.
            let file_path = text(&excerpt.review, "filePath");
            let label = link_label(&review_label(
                file_path,
                excerpt.line_start,
                excerpt.line_end,
            ));
            let context_id = format!("review_{}", excerpt.id);
            links.push(format!(
                "[{label}](hal-c2-context://v1/review-comment/{context_id})"
            ));
            let mut record = excerpt.review.clone();
            record.insert("version".into(), json!(1));
            record.insert("contextId".into(), json!(context_id));
            record.insert("kind".into(), json!("review-comment"));
            record.insert("label".into(), json!(label));
            record.insert("text".into(), json!(excerpt.text));
            records.push(Json::Object(record));
            continue;
        }
        // An excerpt whose text is gone has nothing to send.
        if excerpt.text.trim().is_empty() {
            continue;
        }
        let range = if excerpt.line_start == excerpt.line_end {
            format!("line {}", excerpt.line_start)
        } else {
            format!("lines {}-{}", excerpt.line_start, excerpt.line_end)
        };
        let label = link_label(&format!("{} {range}", excerpt.terminal_label));
        let context_id = format!("terminal_{}", excerpt.id);
        links.push(format!(
            "[{label}](hal-c2-context://v1/terminal/{context_id})"
        ));
        records.push(json!({
            "version": 1,
            "contextId": context_id,
            "kind": "terminal",
            "label": label,
            "terminalId": excerpt.terminal_id,
            "terminalLabel": excerpt.terminal_label,
            "lineStart": excerpt.line_start,
            "lineEnd": excerpt.line_end,
            "text": excerpt.text,
        }));
    }
    // A quote is a link with no record, and a thread's record has its link
    // in the text already: either alone adds its half.
    if links.is_empty() && records.is_empty() {
        return;
    }
    if !links.is_empty() {
        let joined = links.join(" ");
        let current = text(message, "text").to_owned();
        let next = if current.is_empty() {
            joined
        } else {
            format!("{current}\n\n{joined}")
        };
        message.insert("text".into(), json!(next));
    }
    if records.is_empty() {
        return;
    }
    let mut context = message
        .get("context")
        .and_then(Json::as_object)
        .cloned()
        .unwrap_or_default();
    let mut existing = context
        .get("records")
        .and_then(Json::as_array)
        .cloned()
        .unwrap_or_default();
    existing.extend(records);
    context.insert("version".into(), json!(1));
    context.insert("records".into(), Json::Array(existing));
    message.insert("context".into(), Json::Object(context));
}

/// Review comments added to question answers (by question), as a message
/// carries them: each question's answer gets its comments' links (a list
/// one more item of them), and the records they point at come back as the
/// answer's `context`, none with no comments.
pub fn with_comments(answers: &mut Obj, comments: &BTreeMap<String, Vec<Excerpt>>) -> Option<Json> {
    let mut message = Obj::new();
    for (question, excerpts) in comments {
        let answer = answers.get(question).cloned().unwrap_or(Json::Null);
        let typed = answer.as_str().unwrap_or_default().to_owned();
        message.insert("text".into(), json!(typed));
        with_excerpts(&mut message, excerpts);
        let linked = text(&message, "text").to_owned();
        if linked == typed {
            continue;
        }
        let next = match answer {
            Json::Array(mut items) => {
                items.push(json!(linked));
                Json::Array(items)
            }
            _ => json!(linked),
        };
        answers.insert(question.clone(), next);
    }
    message.remove("context")
}

/// What the stash menu shows of an entry: its text (a quote reads as its
/// text and comment, assistantCitationsToPlainText) on one line, cut to 90;
/// "(empty)" with none, else what it holds instead: "(N images)",
/// "(N files)", or "(N attachments)" for both.
pub fn stash_snippet(entry: &StashEntry) -> String {
    let mut snippet = entry.text.clone();
    for excerpt in &entry.excerpts {
        if excerpt.citation.is_empty() {
            continue;
        }
        snippet.push(' ');
        snippet.push_str(text(&excerpt.citation, "text"));
        let comment = text(&excerpt.citation, "comment");
        if !comment.is_empty() {
            snippet.push_str(" Comment: ");
            snippet.push_str(comment);
        }
    }
    let snippet = simplified(&snippet);
    if utf16_len(&snippet) > 90 {
        return format!("{}…", left(&snippet, 90));
    }
    if !snippet.is_empty() {
        return snippet;
    }
    let all = entry.attachments.len();
    let files = entry.attachments.iter().filter(|a| a.file).count();
    let kind = match files {
        0 => "image",
        _ if files == all => "file",
        _ => "attachment",
    };
    match all {
        0 => "(empty)".into(),
        1 => format!("(1 {kind})"),
        n => format!("({n} {kind}s)"),
    }
}

/// QLocale::formattedDataSize with one decimal in IEC units: "512 bytes",
/// "1.5 KiB".
pub fn data_size(bytes: i64) -> String {
    const UNITS: [&str; 6] = ["KiB", "MiB", "GiB", "TiB", "PiB", "EiB"];
    let magnitude = bytes.unsigned_abs();
    if magnitude < 1024 {
        return format!("{bytes} bytes");
    }
    let power = ((63 - magnitude.leading_zeros()) / 10).min(6) as i32;
    let value = bytes as f64 / 1024f64.powi(power);
    format!("{value:.1} {}", UNITS[power as usize - 1])
}

/// What a draft shows in the sidebar: its text's first line, else how many
/// attachments and excerpts it carries; None for an empty draft.
pub fn preview_of(text: &str, carried: usize) -> Option<String> {
    let text = text.trim();
    if !text.is_empty() {
        return Some(text.split('\n').next().unwrap_or_default().to_owned());
    }
    match carried {
        0 => None,
        1 => Some("1 attachment".into()),
        n => Some(format!("{n} attachments")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::controllers::composer::kept::Attachment;
    use crate::thread_view::summary::approval_kind;

    fn obj(value: Json) -> Obj {
        value.as_object().cloned().unwrap()
    }

    #[test]
    fn only_a_full_access_override_says_why_it_asked() {
        assert_eq!(
            full_access_why("provider_check"),
            "Full access still asks: Claude's own safety check"
        );
        assert_eq!(
            full_access_why("ask_rule"),
            "Full access still asks: your ask rule"
        );
        assert_eq!(full_access_why(""), "");
    }

    #[test]
    fn a_text_is_cut_only_over_its_limit_and_says_so() {
        for fits in [
            String::new(),
            "x".repeat(63_999),
            "😀".repeat(MAX_TERMINAL_TEXT / 2),
        ] {
            assert_eq!(truncated(&fits, MAX_TERMINAL_TEXT), None);
        }
        assert_eq!(
            truncated(&"x".repeat(64_001), MAX_TERMINAL_TEXT),
            Some(format!("{}\n… truncated …", "x".repeat(63_986)))
        );
        // Never half an emoji: the one the cut falls in goes whole.
        assert_eq!(
            truncated(&format!("x{}", "😀".repeat(40_000)), MAX_TERMINAL_TEXT),
            Some(format!("x{}\n… truncated …", "😀".repeat(31_992)))
        );
    }

    #[test]
    fn a_long_thread_title_is_cut_to_what_its_record_holds() {
        let thread = obj(json!({
            "environmentId": "env-1", "threadId": "t1", "title": "😀".repeat(101),
        }));
        let mut message = Obj::new();
        with_excerpts(
            &mut message,
            &[Excerpt {
                thread,
                ..Excerpt::default()
            }],
        );
        assert_eq!(
            message["context"]["records"][0]["title"],
            json!("😀".repeat(100))
        );
    }

    #[test]
    fn approval_titles_name_the_kind() {
        assert_eq!(approval_title("command"), "Command approval");
        assert_eq!(approval_title("mcp-elicitation"), "App access approval");
        assert_eq!(approval_title("file-read"), "File read approval");
        assert_eq!(approval_title("permission"), "App permission approval");
        assert_eq!(approval_title("file-change"), "File change approval");
        for (request_type, title) in [
            ("exec_command_approval", "Command approval"),
            ("command_execution_approval", "Command approval"),
            ("dynamic_tool_call", "Command approval"),
            ("apply_patch_approval", "File change approval"),
            ("file_change_approval", "File change approval"),
            ("file_read_approval", "File read approval"),
            ("mcp_elicitation_approval", "App access approval"),
            ("permission_approval", "App permission approval"),
        ] {
            let item = obj(json!({"type": "approval_request", "requestType": request_type}));
            assert_eq!(
                approval_title(approval_kind(&item)),
                title,
                "{request_type}"
            );
        }
        assert_eq!(default_approval_options()[0]["decision"], "accept");
        assert_eq!(default_approval_options().as_array().unwrap().len(), 4);
    }

    #[test]
    fn question_without_options_or_custom_answer_is_not_answerable() {
        assert!(!question_answerable(&obj(json!({
            "id": "database",
            "question": "Which database?",
            "options": [],
            "allowCustomAnswer": false,
        }))));
        assert!(!question_answerable(&obj(json!({
            "id": "database",
            "question": "Which database?",
            "allowCustomAnswer": false,
        }))));
        assert!(question_answerable(&obj(json!({
            "id": "database",
            "question": "Which database?",
            "options": [],
            "allowCustomAnswer": true,
        }))));
        assert!(question_answerable(&obj(json!({
            "id": "database",
            "question": "Which database?",
            "options": [],
        }))));
        assert!(question_answerable(&obj(json!({
            "id": "database",
            "question": "Which database?",
            "options": [{"label": "SQLite"}],
            "allowCustomAnswer": false,
        }))));
    }

    #[test]
    fn a_stale_request_reads_as_gone() {
        assert!(stale_request("No pending request req-1"));
        assert!(stale_request("Stale pending approval"));
        assert!(stale_request("unknown pending user input"));
        assert!(!stale_request("provider crashed"));
    }

    #[test]
    fn items_come_in_ordinal_order() {
        let mut items = BTreeMap::new();
        items.insert(
            "a".into(),
            obj(json!({"type": "user_message", "ordinal": 3})),
        );
        items.insert(
            "b".into(),
            obj(json!({"type": "user_message", "ordinal": 1.5})),
        );
        items.insert(
            "c".into(),
            obj(json!({"type": "assistant_message", "ordinal": 0})),
        );
        let found = items_of(&items, "user_message");
        assert_eq!(found.len(), 2);
        assert_eq!(found[0]["ordinal"], 1.5);
    }

    #[test]
    fn a_launch_title_is_the_prompt_cut_to_fifty() {
        assert_eq!(launch_title("  fix it ", ""), "fix it");
        assert_eq!(launch_title("", "shot.png"), "Image: shot.png");
        assert_eq!(launch_title(" ", ""), "New thread");
        let long = "x".repeat(60);
        assert_eq!(launch_title(&long, ""), format!("{}...", "x".repeat(50)));
        // UTF-16 units: an emoji is two.
        let emoji = "😀".repeat(30);
        assert_eq!(launch_title(&emoji, ""), format!("{}...", "😀".repeat(25)));
    }

    #[test]
    fn the_images_signature_names_each_image() {
        let targets = obj(json!({
            "t2": [{"id": "b", "remoteId": "", "upload": "failed"}],
            "t1": [{"id": "a", "remoteId": "r1"}],
        }));
        assert_eq!(images_signature(&targets), "t1/a/r1\nt2/b/failed");
    }

    #[test]
    fn the_newest_user_message_skips_agents_and_the_excepted() {
        let mut messages = BTreeMap::new();
        messages.insert(
            "m1".into(),
            obj(json!({"role": "user", "createdAt": "2026-01-01T00:00:01.000Z"})),
        );
        messages.insert(
            "m2".into(),
            obj(json!({"role": "user", "createdAt": "2026-01-01T00:00:03.000Z"})),
        );
        messages.insert(
            "m3".into(),
            obj(json!({"role": "user", "createdBy": "agent", "createdAt": "2026-01-01T00:00:09.000Z"})),
        );
        messages.insert(
            "m4".into(),
            obj(json!({"role": "assistant", "createdAt": "2026-01-01T00:00:09.000Z"})),
        );
        messages.insert(
            "m5".into(),
            obj(json!({"role": "user", "createdAt": "2026-01-01T00:00:03.000Z"})),
        );
        assert_eq!(newest_user_message(&messages, &HashSet::new()), "m5");
        let except = HashSet::from(["m5".to_owned(), "m2".to_owned()]);
        assert_eq!(newest_user_message(&messages, &except), "m1");
        assert_eq!(newest_user_message(&BTreeMap::new(), &HashSet::new()), "");
    }

    #[test]
    fn a_recalled_prompt_is_what_the_user_typed() {
        assert_eq!(recallable("  Ultrathink:\nfix the bug "), "fix the bug");
        assert_eq!(
            recallable("look [Terminal 1 line 2](hal-c2-context://v1/terminal/terminal_x)"),
            "look"
        );
        assert_eq!(recallable("PLEASE IMPLEMENT THIS PLAN:\n# Plan"), "");
    }

    #[test]
    fn a_citation_link_encodes_its_parts() {
        let citation = obj(json!({
            "environmentId": "env 1", "threadId": "t/1", "messageId": "m1",
            "text": "a b&c", "start": 3, "end": 7.0, "comment": "é",
        }));
        assert_eq!(
            citation_link(&citation),
            "[Assistant quote](hal-c2-citation://v1/env%201/t%2F1/m1?text=a+b%26c&start=3&end=7&comment=%C3%A9)"
        );
    }

    #[test]
    fn a_review_label_names_the_lines() {
        assert_eq!(review_label("src/a.ts", 4, 4), "src/a.ts L4");
        assert_eq!(review_label("src/a.ts", 4, 9), "src/a.ts L4-9");
    }

    fn excerpt(id: &str) -> Excerpt {
        Excerpt {
            id: id.into(),
            line_start: 1,
            line_end: 1,
            ..Excerpt::default()
        }
    }

    #[test]
    fn excerpts_become_links_and_records() {
        let mut message = obj(json!({"text": "look"}));
        let terminal = Excerpt {
            terminal_id: "term-1".into(),
            terminal_label: "Terminal [1]".into(),
            line_start: 2,
            line_end: 4,
            text: "ls".into(),
            ..excerpt("x")
        };
        let blank = Excerpt {
            terminal_label: "T".into(),
            text: "  ".into(),
            ..excerpt("blank")
        };
        let review = Excerpt {
            text: "rename".into(),
            line_start: 10,
            line_end: 10,
            review: obj(json!({"filePath": "src/a.ts", "diff": "+x"})),
            ..excerpt("r")
        };
        let quote = Excerpt {
            citation: obj(
                json!({"environmentId": "e", "threadId": "t", "messageId": "m", "text": "q"}),
            ),
            ..excerpt("c")
        };
        with_excerpts(&mut message, &[terminal, blank, review, quote]);
        assert_eq!(
            message["text"],
            "look\n\n[Terminal 1 lines 2-4](hal-c2-context://v1/terminal/terminal_x) \
             [src/a.ts L10](hal-c2-context://v1/review-comment/review_r) \
             [Assistant quote](hal-c2-citation://v1/e/t/m?text=q)"
        );
        let records = message["context"]["records"].as_array().unwrap();
        assert_eq!(records.len(), 2);
        assert_eq!(records[0]["kind"], "terminal");
        assert_eq!(records[0]["label"], "Terminal 1 lines 2-4");
        assert_eq!(records[1]["kind"], "review-comment");
        assert_eq!(records[1]["diff"], "+x");
        assert_eq!(message["context"]["version"], 1);
    }

    #[test]
    fn comments_go_with_the_answers_they_were_added_to() {
        let review = |id: &str| Excerpt {
            line_start: 10,
            line_end: 14,
            text: "why".into(),
            review: obj(json!({"filePath": "src/auth.ts", "diff": "+x"})),
            ..excerpt(id)
        };
        let mut answers = obj(json!({"db": "<cfg/>", "cache": ["Redis"], "queue": "Kafka"}));
        let comments = BTreeMap::from([
            ("db".to_owned(), vec![review("a")]),
            ("cache".to_owned(), vec![review("b")]),
        ]);
        let context = with_comments(&mut answers, &comments).unwrap();
        let link = |id: &str| {
            format!("[src/auth.ts L10-14](hal-c2-context://v1/review-comment/review_{id})")
        };
        assert_eq!(answers["db"], format!("<cfg/>\n\n{}", link("a")));
        assert_eq!(answers["cache"], json!(["Redis", link("b")]));
        assert_eq!(answers["queue"], "Kafka");
        let records = context["records"].as_array().unwrap();
        // Records follow the questions' ids: "cache" before "db".
        assert_eq!(records.len(), 2);
        assert_eq!(records[0]["text"], "why");
        assert_eq!(records[0]["contextId"], "review_b");
        assert_eq!(records[1]["contextId"], "review_a");
        assert!(with_comments(&mut answers, &BTreeMap::new()).is_none());
    }

    #[test]
    fn a_quote_reads_as_its_words() {
        assert_eq!(
            quoted_plainly(
                "see [Assistant quote](hal-c2-citation://v1/e/t/m?text=a+b%26c&start=0&comment=why)"
            ),
            "see a b&c Comment: why"
        );
        assert_eq!(quoted_plainly("plain"), "plain");
    }

    #[test]
    fn a_quote_alone_adds_only_its_link() {
        let mut message = obj(json!({"text": ""}));
        let quote = Excerpt {
            citation: obj(json!({"text": "q"})),
            ..excerpt("c")
        };
        with_excerpts(&mut message, &[quote]);
        assert_eq!(
            message["text"],
            "[Assistant quote](hal-c2-citation://v1///?text=q)"
        );
        assert!(message.get("context").is_none());
    }

    #[test]
    fn a_stash_snippet_reads_on_one_line() {
        let mut entry = StashEntry {
            text: "fix\n\n  the   bug".into(),
            ..StashEntry::default()
        };
        assert_eq!(stash_snippet(&entry), "fix the bug");
        entry.excerpts.push(Excerpt {
            citation: obj(json!({"text": "quoted", "comment": "why"})),
            ..excerpt("c")
        });
        assert_eq!(stash_snippet(&entry), "fix the bug quoted Comment: why");
        entry.text = "y".repeat(100);
        entry.excerpts.clear();
        assert_eq!(stash_snippet(&entry), format!("{}…", "y".repeat(90)));
        entry.text.clear();
        assert_eq!(stash_snippet(&entry), "(empty)");
        entry.attachments.push(Attachment::default());
        assert_eq!(stash_snippet(&entry), "(1 image)");
        entry.attachments.push(Attachment::default());
        assert_eq!(stash_snippet(&entry), "(2 images)");
        entry.attachments[0].file = true;
        assert_eq!(stash_snippet(&entry), "(2 attachments)");
        entry.attachments.truncate(1);
        assert_eq!(stash_snippet(&entry), "(1 file)");
    }

    #[test]
    fn data_sizes_read_as_qt_writes_them() {
        assert_eq!(data_size(512), "512 bytes");
        assert_eq!(data_size(1024), "1.0 KiB");
        assert_eq!(data_size(1536), "1.5 KiB");
        assert_eq!(data_size(3 * 1024 * 1024), "3.0 MiB");
    }

    #[test]
    fn a_draft_preview_is_its_first_line_or_its_count() {
        assert_eq!(preview_of("  first\nsecond", 3).as_deref(), Some("first"));
        assert_eq!(preview_of("", 1).as_deref(), Some("1 attachment"));
        assert_eq!(preview_of(" ", 2).as_deref(), Some("2 attachments"));
        assert_eq!(preview_of("", 0), None);
    }

    #[test]
    fn left_and_right_count_utf16_units() {
        assert_eq!(left("a😀b", 3), "a😀");
        assert_eq!(right("abcdef", 2), "ef");
        assert_eq!(right("ab", 5), "ab");
    }
}
