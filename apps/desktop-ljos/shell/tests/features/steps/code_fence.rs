//! The fences of the fake MC's Markdown (CodeFence.h), as
//! HalC2.Space.Markdown reads and writes them; `tests/code_fence_parity.rs`
//! holds them to the MC's own fixture (apps/server-ex/test/fixtures/space/
//! code-fences.json). Kept free of the harness so that test can include it.

use serde_json::{Value, json};

fn text(value: &Value) -> String {
    value.as_str().unwrap_or_default().to_owned()
}

pub fn fence_opens(line: &str) -> String {
    let trimmed = line
        .strip_prefix("   ")
        .or_else(|| line.strip_prefix("  "))
        .or_else(|| line.strip_prefix(' '))
        .unwrap_or(line);
    if line.len() - trimmed.len() > 3 {
        return String::new();
    }
    let first = trimmed.chars().next();
    if first != Some('`') && first != Some('~') {
        return String::new();
    }
    let marks: String = trimmed.chars().take_while(|c| Some(*c) == first).collect();
    if marks.len() < 3 {
        return String::new();
    }
    if first == Some('`') && trimmed[marks.len()..].contains('`') {
        return String::new();
    }
    marks
}

pub fn fence_closes(line: &str, marks: &str) -> bool {
    let trimmed = line.trim_start_matches(' ');
    if line.len() - trimmed.len() > 3 {
        return false;
    }
    let Some(first) = marks.chars().next() else {
        return false;
    };
    let run: String = trimmed.chars().take_while(|c| *c == first).collect();
    run.len() >= 3 && run.len() >= marks.len() && trimmed[run.len()..].trim().is_empty()
}

pub fn fence_write(code: &Value) -> String {
    let said = text(&code["text"]);
    let lines: Vec<&str> = if said.is_empty() {
        Vec::new()
    } else {
        said.split('\n').collect()
    };
    let mut marks = text(&code["fence"]);
    if marks.is_empty() {
        marks = "```".into();
    }
    while lines.iter().any(|line| fence_closes(line, &marks)) {
        marks.push(marks.chars().next().unwrap_or('`'));
    }
    let open = format!("{marks}{}{}", text(&code["language"]), text(&code["info"]));
    let mut out = vec![open];
    out.extend(lines.iter().map(|l| (*l).to_owned()));
    out.push(marks);
    out.join("\n")
}

pub fn fence_read(lines: &[String], at: usize) -> (Value, usize) {
    let block = |kind: &str, said: &str| json!({"kind": kind, "text": said, "checked": false, "linkedPageId": Value::Null});
    let marks = fence_opens(&lines[at]);
    let mut end = at + 1;
    while end < lines.len() && !fence_closes(&lines[end], &marks) {
        end += 1;
    }
    if end == lines.len() {
        let mut last = end;
        while last > at + 1 && lines[last - 1].trim().is_empty() {
            last -= 1;
        }
        return (block("raw", &lines[at..last].join("\n")), lines.len());
    }
    let written = lines[at..=end].join("\n");
    // The opening must be at the line's start to be code.
    let opening = &lines[at];
    let Some(first) = opening.chars().next() else {
        return (block("raw", &written), end + 1);
    };
    if first != '`' && first != '~' {
        return (block("raw", &written), end + 1);
    }
    let run: String = opening.chars().take_while(|c| *c == first).collect();
    if run.len() < 3 {
        return (block("raw", &written), end + 1);
    }
    let rest = &opening[run.len()..];
    let (language, info) = match rest.find(|c: char| c.is_whitespace()) {
        _ if rest.is_empty() => ("", ""),
        Some(i) => (&rest[..i], &rest[i..]),
        None => (rest, ""),
    };
    // A language word must be one non-space run; everything else is raw.
    if language.is_empty() && !rest.is_empty() {
        return (block("raw", &written), end + 1);
    }
    let mut fenced = block("code", &lines[at + 1..end].join("\n"));
    if run != "```" {
        fenced["fence"] = json!(run);
    }
    if !language.is_empty() {
        fenced["language"] = json!(language);
    }
    if !info.is_empty() {
        fenced["info"] = json!(info);
    }
    if fence_write(&fenced) == written {
        (fenced, end + 1)
    } else {
        (block("raw", &written), end + 1)
    }
}
