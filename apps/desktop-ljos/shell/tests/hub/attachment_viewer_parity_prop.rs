//! Opening a sent attachment against an MC that holds every signature and
//! every download and answers them in any order (tst_AttachmentViewerProp.cpp,
//! hal-c2#2072), while the user opens others, retries, saves and closes.
//!
//! What the user is promised: the viewer only ever shows what they last
//! opened, loading until the latest fetch is answered; an answer to an older
//! request, however late, changes nothing; a closed viewer stays closed; and
//! a save lands in its folder whatever the viewer does meanwhile, and
//! disturbs nothing.

use hal_c2_shell::controller;
use hal_c2_shell::controllers::attachment_viewer::AttachmentViewer;
use proptest::prelude::*;
use serde_json::{Value as Json, json};

use crate::Hub;
use crate::composer::on_threads;
use crate::page::failure;

const IDS: [&str; 2] = ["a", "b"];
const UNAVAILABLE: &str = "The attachment is unavailable.";

fn contents_of(id: &str) -> String {
    format!("the contents of {id}")
}

/// A request: which fetch of the viewer it belongs to, for which attachment.
#[derive(Clone, Debug)]
#[allow(dead_code)]
struct Held {
    request: u32,
    id: String,
    save: bool,
}

#[derive(Clone, Debug, Default)]
struct Model {
    open: String,
    /// "loading", "text" or "failed", while something is open.
    kind: &'static str,
    request: u32,
    signatures: Vec<Held>,
    downloads: Vec<Held>,
    saved: usize,
}

impl Model {
    fn fetching(&mut self, id: &str) {
        self.open = id.to_owned();
        self.kind = "loading";
        self.request += 1;
        self.signatures.push(Held {
            request: self.request,
            id: id.to_owned(),
            save: false,
        });
    }
}

#[derive(Clone, Debug)]
enum Op {
    View(usize),
    Retry,
    Save,
    Close,
    /// The MC signs a held address, or refuses to. Only the latest fetch goes
    /// on to download it; an older one's answer is dropped.
    AnswerSignature(prop::sample::Index, bool),
    /// The MC serves a held download: the attachment, or nothing.
    AnswerDownload(prop::sample::Index, bool),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => (0..IDS.len()).prop_map(Op::View),
        1 => Just(Op::Retry),
        1 => Just(Op::Save),
        1 => Just(Op::Close),
        2 => (any::<prop::sample::Index>(), any::<bool>()).prop_map(|(i, r)| Op::AnswerSignature(i, r)),
        2 => (any::<prop::sample::Index>(), any::<bool>()).prop_map(|(i, g)| Op::AnswerDownload(i, g)),
    ]
}

/// The calls to `method` the MC holds, oldest first, as call indexes.
fn held(hub: &Hub, method: &str) -> Vec<usize> {
    let calls = hub.mc.calls.borrow();
    (0..calls.len())
        .filter(|&i| calls[i].1 == method && hub.mc.is_pending(i))
        .filter(|&i| method != "assets.createUrl" || calls[i].2["resource"]["_tag"] == "attachment")
        .collect()
}

fn saved(folder: &std::path::Path) -> usize {
    std::fs::read_dir(folder).map_or(0, |files| files.count())
}

fn check(model: &Model, hub: &Hub, folder: &std::path::Path) -> Result<(), TestCaseError> {
    prop_assert_eq!(held(hub, "assets.createUrl").len(), model.signatures.len());
    prop_assert_eq!(held(hub, "http.download").len(), model.downloads.len());
    prop_assert_eq!(saved(folder), model.saved);
    let shown = hub.published("attachmentViewer");
    if model.open.is_empty() {
        prop_assert!(shown.is_null(), "{shown}");
        return Ok(());
    }
    prop_assert_eq!(shown["id"].as_str(), Some(model.open.as_str()));
    prop_assert_eq!(shown["kind"].as_str(), Some(model.kind));
    if model.kind == "text" {
        let want = contents_of(&model.open);
        prop_assert_eq!(shown["text"].as_str(), Some(want.as_str()));
    }
    if model.kind == "failed" {
        prop_assert_eq!(shown["problem"].as_str(), Some(UNAVAILABLE));
    }
    Ok(())
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 48, ..ProptestConfig::default() })]

    #[test]
    fn the_viewer_shows_only_what_was_last_opened(ops in proptest::collection::vec(op(), 1..30)) {
        let hub = on_threads(&["t1"]);
        let folder = crate::workspace::scratch("attachment-viewer-parity").join("saved");
        controller::with::<AttachmentViewer, _>(&hub.engine, |v, _| {
            v.set_save_folder(Some(folder.clone()));
        })
        .expect("the viewer");
        let mut model = Model::default();
        let mut signed = 0;
        for op in ops {
            match op {
                Op::View(i) => {
                    let id = IDS[i];
                    model.fetching(id);
                    hub.dispatch(
                        "attachment.sent.view",
                        json!({"id": id, "name": format!("{id}.txt"), "mimeType": "text/plain"}),
                    );
                }
                Op::Retry => {
                    if model.open.is_empty() {
                        continue;
                    }
                    let id = model.open.clone();
                    model.fetching(&id);
                    hub.dispatch("attachment.viewer.retry", json!({}));
                }
                Op::Save => {
                    if model.open.is_empty() {
                        continue;
                    }
                    let id = model.open.clone();
                    model.signatures.push(Held { request: 0, id, save: true });
                    hub.dispatch("attachment.viewer.save", json!({}));
                }
                Op::Close => {
                    model.open.clear();
                    model.kind = "";
                    model.request += 1;
                    hub.dispatch("attachment.viewer.close", json!({}));
                }
                Op::AnswerSignature(at, refuse) => {
                    if model.signatures.is_empty() {
                        continue;
                    }
                    let i = at.index(model.signatures.len());
                    let call = held(&hub, "assets.createUrl")[i];
                    let h = model.signatures.remove(i);
                    if h.save || h.request == model.request {
                        if !refuse {
                            model.downloads.push(h.clone());
                        } else if !h.save {
                            model.kind = "failed";
                        }
                    }
                    let id = hub.mc.calls.borrow()[call].2["resource"]["attachmentId"]
                        .as_str()
                        .unwrap_or_default()
                        .to_owned();
                    let answer = if refuse {
                        Err(failure("No such attachment."))
                    } else {
                        signed += 1;
                        Ok(json!({
                            "relativeUrl": format!("/api/assets/attachment/{id}?n={signed}"),
                            "expiresAt": 4_102_444_800_000_i64,
                        }))
                    };
                    hub.mc.reply(&hub.engine, call, answer);
                }
                Op::AnswerDownload(at, gone) => {
                    if model.downloads.is_empty() {
                        continue;
                    }
                    let i = at.index(model.downloads.len());
                    let call = held(&hub, "http.download")[i];
                    let h = model.downloads.remove(i);
                    if h.save {
                        model.saved += usize::from(!gone);
                    } else if h.request == model.request {
                        model.kind = if gone { "failed" } else { "text" };
                    }
                    let url = hub.mc.calls.borrow()[call].2["relativeUrl"]
                        .as_str()
                        .unwrap_or_default()
                        .to_owned();
                    let id = url
                        .rsplit('/')
                        .next()
                        .and_then(|rest| rest.split('?').next())
                        .unwrap_or_default()
                        .to_owned();
                    let answer: Result<Json, _> = if gone {
                        Err(failure("HTTP 404 Not Found"))
                    } else {
                        Ok(Json::String(contents_of(&id)))
                    };
                    hub.mc.reply(&hub.engine, call, answer);
                }
            }
            check(&model, &hub, &folder)?;
        }
    }
}
