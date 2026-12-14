//! tst_CodeFence (mobile-qt, hal-c2#2072): the fake MC's fences against what
//! the MC reads and writes. apps/server-ex/test/hal_c2/space_markdown_test.exs
//! holds `code-fences.json` to `HalC2.Space.Markdown`; this holds the fake
//! MC's copy of the fence rules (the Space page import and export steps) to
//! the same file.

#[path = "features/steps/code_fence.rs"]
#[allow(dead_code)]
mod code_fence;

use serde_json::{Value, json};

fn fences() -> Value {
    let path = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../server-ex/test/fixtures/space/code-fences.json"
    );
    let fences: Value = serde_json::from_str(&std::fs::read_to_string(path).expect(path))
        .expect("code-fences.json is JSON");
    assert!(!fences["read"].as_array().expect("read cases").is_empty());
    fences
}

#[test]
fn it_reads_as_the_mc_does() {
    // Each case is one fence, maybe with blank lines after it.
    for case in fences()["read"].as_array().unwrap() {
        let markdown = case["markdown"].as_str().unwrap();
        let lines: Vec<String> = markdown.split('\n').map(str::to_owned).collect();
        assert!(!code_fence::fence_opens(&lines[0]).is_empty(), "{markdown}");
        let (read, next) = code_fence::fence_read(&lines, 0);
        assert_eq!(json!([read]), case["blocks"], "{markdown}");
        assert_eq!(next, lines.len(), "{markdown}");
    }
}

#[test]
fn a_backtick_after_backticks_opens_no_fence() {
    for line in fences()["notFences"].as_array().unwrap() {
        let line = line.as_str().unwrap();
        assert!(code_fence::fence_opens(line).is_empty(), "{line}");
    }
}

#[test]
fn it_writes_as_the_mc_does() {
    for case in fences()["write"].as_array().unwrap() {
        assert_eq!(
            code_fence::fence_write(&case["block"]),
            case["markdown"].as_str().unwrap()
        );
    }
}
