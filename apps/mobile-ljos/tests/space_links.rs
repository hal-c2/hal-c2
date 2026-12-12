//! Phone Space link rendering and resolution (#2026):
//! `[[wikilinks]]`, `[[target|label]]`, and `[label](#pageId)` inside
//! `SpaceBlockRow` (live pages, generated blocks, and historical versions)
//! render as real clickable links, open live targets, reject missing and
//! trashed targets with feedback, and leave code-masked wikilinks plain.

use std::cell::{Cell, RefCell};
use std::rc::Rc;

use hal_c2_mobile::pairing::{self, Environment};
use hal_c2_shell::Launch;
use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::{Mc, McError, OnFrame, OnReady, Reply, Resume, SubId};
use ljos::App;
use ljos::item::{PointerEvent, PointerId, PointerSource};
use ljos::prelude::{Engine, ObjectId, Value};
use ljos::testing::TestWindow;
use serde_json::json;

const UPDATED: &str = "2026-09-23T10:00:00.000Z";
const SPACE_ID: &str = "sp-1";
const PAGE_HUB: &str = "11111111-1111-4111-8111-111111111111";
const PAGE_ROADMAP: &str = "22222222-2222-4222-8222-222222222222";
const PAGE_OLD: &str = "33333333-3333-4333-8333-333333333333";
const PAGE_ARCHIVE: &str = "44444444-4444-4444-8444-444444444444";
const PAGE_SPEC: &str = "55555555-5555-4555-8555-555555555555";
const PAGE_MISSING: &str = "99999999-9999-4999-8999-999999999999";

#[derive(Default)]
struct FakeMc {
    ready: Cell<bool>,
    on_ready: RefCell<Vec<OnReady>>,
    calls: RefCell<Vec<(String, String, Json)>>,
    replies: RefCell<Vec<Option<Reply>>>,
    next: Cell<u64>,
    subs: RefCell<Vec<(SubId, Json, Option<OnFrame>)>>,
}

impl FakeMc {
    fn hello(&self, engine: &Engine) {
        self.ready.set(true);
        let listeners = std::mem::take(&mut *self.on_ready.borrow_mut());
        for mut listener in listeners {
            listener(engine, true);
        }
    }

    fn answer(&self, engine: &Engine, method: &str, result: Result<Json, McError>) {
        let index = {
            let calls = self.calls.borrow();
            let replies = self.replies.borrow();
            (0..calls.len()).find(|&i| calls[i].1 == method && replies[i].is_some())
        }
        .unwrap_or_else(|| panic!("no unanswered {method}; calls={:?}", self.calls.borrow()));
        let reply = self.replies.borrow_mut()[index].take().expect("unanswered");
        reply(engine, result);
    }

    fn send_stream(&self, engine: &Engine, stream: &str, frame: Json) {
        let frame = frame.as_object().expect("frame object").clone();
        let ids: Vec<SubId> = self
            .subs
            .borrow()
            .iter()
            .filter(|(_, shape, _)| shape["type"] == "stream" && shape["stream"] == stream)
            .map(|(id, _, _)| *id)
            .collect();
        assert!(
            !ids.is_empty(),
            "no subscription for stream {stream:?}; subs={:?}",
            self.subs
                .borrow()
                .iter()
                .map(|(_, shape, _)| shape.clone())
                .collect::<Vec<_>>()
        );
        for id in ids {
            let handler = self
                .subs
                .borrow_mut()
                .iter_mut()
                .find(|sub| sub.0 == id)
                .and_then(|sub| sub.2.take());
            let Some(mut handler) = handler else { continue };
            handler(engine, &frame);
            if let Some(sub) = self.subs.borrow_mut().iter_mut().find(|sub| sub.0 == id) {
                sub.2 = Some(handler);
            }
        }
    }
}

impl Mc for FakeMc {
    fn is_ready(&self) -> bool {
        self.ready.get()
    }

    fn environment(&self) -> String {
        "env-1".into()
    }

    fn call(&self, environment: &str, method: &str, payload: Json, reply: Reply) {
        self.calls
            .borrow_mut()
            .push((environment.into(), method.into(), payload));
        self.replies.borrow_mut().push(Some(reply));
    }

    fn subscribe(&self, shape: Json, on_frame: OnFrame, _resume: Option<Resume>) -> SubId {
        self.next.set(self.next.get() + 1);
        let id = SubId(self.next.get());
        self.subs.borrow_mut().push((id, shape, Some(on_frame)));
        id
    }

    fn unsubscribe(&self, id: SubId) {
        self.subs.borrow_mut().retain(|sub| sub.0 != id);
    }

    fn more(&self, _id: SubId, _items: u32) {}

    fn on_ready_changed(&self, f: OnReady) {
        self.on_ready.borrow_mut().push(f);
    }

    fn open(&self, _origin: &str, _token: &str) -> Result<(), String> {
        Ok(())
    }
}

struct Phone {
    engine: Engine,
    window: TestWindow,
    root: ObjectId,
    mc: Rc<FakeMc>,
    _home: tempfile::TempDir,
}

impl Phone {
    fn start(name: &str, hub_blocks: Vec<Json>) -> Phone {
        let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).expect("temp home");
        let dir = |part: &str| Some(home.path().join(part));
        let data = home.path().join("data");
        assert!(pairing::save(
            &data.join("pairing.json"),
            &Environment {
                origin: "http://127.0.0.1:9".into(),
                token: "session".into(),
                label: "env-1".into(),
                environment_id: "env-1".into(),
                expires_at: String::new(),
            },
        ));

        ljos::render::set_fonts(ljos::render::Fonts::Bundled);
        let engine = App::new(name)
            .register(hal_c2_mobile::register)
            .source(hal_c2_mobile::pack())
            .root("Main")
            .build_engine();
        let mut window = TestWindow::new(&engine, 412.0, 915.0);
        let mc = Rc::new(FakeMc::default());
        let launch = Launch {
            config_dir: dir("config"),
            cache_dir: dir("cache"),
            data_dir: dir("data"),
            state_dir: dir("state"),
            ..Launch::default()
        };
        hal_c2_mobile::install(&engine, launch.data_dir.clone(), launch.config_dir.clone());
        hal_c2_shell::start_with(&engine, &launch, mc.clone(), hal_c2_mobile::registrations());
        hal_c2_mobile::start(&engine);
        let root = hal_c2_shell::runtime::open(&engine).expect("phone root");
        window.show(root).expect("show root");
        window.advance(100).expect("at rest");

        mc.hello(&engine);
        window.advance(50).expect("at rest");

        let mut phone = Phone {
            engine,
            window,
            root,
            mc,
            _home: home,
        };

        phone.dispatch("space.open", json!({}));
        phone.mc.send_stream(
            &phone.engine,
            "spaces",
            json!({
                "t": "snapshot",
                "part": 0,
                "done": true,
                "offset": 1,
                "handle": "h-index",
                "rows": [
                    ["space", SPACE_ID, {
                        "id": SPACE_ID,
                        "name": "Notes",
                        "createdAt": UPDATED,
                        "updatedAt": UPDATED,
                    }]
                ]
            }),
        );
        phone
            .mc
            .send_stream(&phone.engine, "spaces", json!({ "t": "live", "offset": 1 }));
        phone.settle();

        phone.dispatch("space.select", json!({ "spaceId": SPACE_ID }));

        let mut rows = vec![
            json!(["page", PAGE_HUB, {
                "id": PAGE_HUB,
                "spaceId": SPACE_ID,
                "parentPageId": null,
                "position": 0,
                "title": "Hub",
                "trashedAt": null,
                "createdAt": UPDATED,
                "updatedAt": UPDATED,
            }]),
            json!(["page", PAGE_ROADMAP, {
                "id": PAGE_ROADMAP,
                "spaceId": SPACE_ID,
                "parentPageId": null,
                "position": 1,
                "title": "Roadmap",
                "trashedAt": null,
                "createdAt": UPDATED,
                "updatedAt": UPDATED,
            }]),
            json!(["page", PAGE_OLD, {
                "id": PAGE_OLD,
                "spaceId": SPACE_ID,
                "parentPageId": null,
                "position": 2,
                "title": "Old",
                "trashedAt": UPDATED,
                "createdAt": UPDATED,
                "updatedAt": UPDATED,
            }]),
            json!(["page", PAGE_ARCHIVE, {
                "id": PAGE_ARCHIVE,
                "spaceId": SPACE_ID,
                "parentPageId": null,
                "position": 3,
                "title": "Archive",
                "trashedAt": UPDATED,
                "createdAt": UPDATED,
                "updatedAt": UPDATED,
            }]),
            json!(["page", PAGE_SPEC, {
                "id": PAGE_SPEC,
                "spaceId": SPACE_ID,
                "parentPageId": PAGE_ARCHIVE,
                "position": 0,
                "title": "Spec",
                "trashedAt": null,
                "createdAt": UPDATED,
                "updatedAt": UPDATED,
            }]),
            json!(["block", "blk-roadmap", {
                "id": "blk-roadmap",
                "pageId": PAGE_ROADMAP,
                "position": 0,
                "kind": "paragraph",
                "text": "Destination page.",
                "createdAt": UPDATED,
                "updatedAt": UPDATED,
            }]),
        ];
        for (idx, mut block) in hub_blocks.into_iter().enumerate() {
            let id = format!("blk-hub-{idx}");
            let obj = block.as_object_mut().expect("block object");
            obj.entry("id").or_insert_with(|| json!(id));
            obj.insert("pageId".into(), json!(PAGE_HUB));
            obj.insert("position".into(), json!(idx));
            obj.entry("kind").or_insert_with(|| json!("paragraph"));
            obj.entry("createdAt").or_insert_with(|| json!(UPDATED));
            obj.entry("updatedAt").or_insert_with(|| json!(UPDATED));
            let row_id = obj["id"].as_str().unwrap().to_owned();
            rows.push(json!(["block", row_id, block]));
        }

        let stream_name = format!("space:{SPACE_ID}");
        phone.mc.send_stream(
            &phone.engine,
            &stream_name,
            json!({
                "t": "snapshot",
                "part": 0,
                "done": true,
                "offset": 1,
                "handle": "h-space",
                "rows": rows,
            }),
        );
        phone.mc.send_stream(
            &phone.engine,
            &stream_name,
            json!({ "t": "live", "offset": 1 }),
        );
        phone.settle();

        phone.open_page(PAGE_HUB);
        phone
    }

    fn settle(&mut self) {
        self.window.advance(50).expect("at rest");
    }

    fn dispatch(&mut self, action: &str, payload: Json) {
        Bridge::of(&self.engine).dispatch(&self.engine, action, payload);
        self.settle();
    }

    fn space_screen(&self) -> ObjectId {
        self.find_named("spaceScreen")
            .expect("spaceScreen is mounted")
    }

    fn open_page(&mut self, page_id: &str) {
        let screen = self.space_screen();
        self.engine
            .invoke_by_name(screen, "openPage", &[Value::from(page_id)])
            .expect("SpaceScreen.openPage");
        self.settle();
        assert_eq!(self.view(), "page");
        assert_eq!(self.page_id(), page_id);
    }

    fn page_id(&self) -> String {
        self.read_str(self.space_screen(), "pageId")
    }

    fn view(&self) -> String {
        self.read_str(self.space_screen(), "view")
    }

    fn read_str(&self, item: ObjectId, prop: &str) -> String {
        let val = self.engine.read_by_name(item, prop);
        match val {
            Value::Undefined | Value::Null => String::new(),
            other => self.engine.to_js_string(&other).to_string(),
        }
    }

    fn find_named(&self, name: &str) -> Option<ObjectId> {
        self.find_under(self.root, &|engine, item| {
            let v = engine.read_by_name(item, "objectName");
            !matches!(v, Value::Undefined | Value::Null) && engine.to_js_string(&v).as_ref() == name
        })
    }

    fn find_under(
        &self,
        from: ObjectId,
        matches: &dyn Fn(&Engine, ObjectId) -> bool,
    ) -> Option<ObjectId> {
        fn walk(
            engine: &Engine,
            item: ObjectId,
            matches: &dyn Fn(&Engine, ObjectId) -> bool,
            depth: usize,
        ) -> Option<ObjectId> {
            if depth > 64 || matches!(engine.read_by_name(item, "visible"), Value::Bool(false)) {
                return None;
            }
            if matches(engine, item) {
                return Some(item);
            }
            engine
                .children(item)
                .into_iter()
                .find_map(|child| walk(engine, child, matches, depth + 1))
        }
        walk(&self.engine, from, matches, 0)
    }

    fn prose_html(&self, markdown_item: ObjectId) -> String {
        let prose = self
            .find_under(markdown_item, &|engine, item| {
                let v = engine.read_by_name(item, "objectName");
                !matches!(v, Value::Undefined | Value::Null)
                    && engine.to_js_string(&v).as_ref() == "markdownProse"
            })
            .expect("markdownProse inside Markdown");
        self.read_str(prose, "text")
    }

    /// Scans `markdown_item` with `linkAt(x, y)` to find the first point whose
    /// link equals `expected_href` (or any non-empty link when `expected_href` is
    /// empty).
    fn find_link_point(
        &self,
        markdown_item: ObjectId,
        expected_href: &str,
    ) -> Option<(f64, f64, String)> {
        let width = self.engine.read_by_name(markdown_item, "width").to_number();
        let height = self
            .engine
            .read_by_name(markdown_item, "height")
            .to_number();
        if !(width > 0.0 && height > 0.0) {
            return None;
        }
        let mut y = 6.0;
        while y < height {
            let mut x = 4.0;
            while x < width {
                let found = self
                    .engine
                    .invoke_by_name(markdown_item, "linkAt", &[Value::from(x), Value::from(y)])
                    .ok()
                    .map(|v| self.engine.to_js_string(&v).to_string())
                    .unwrap_or_default();
                if !found.is_empty() && (expected_href.is_empty() || found == expected_href) {
                    return Some((x, y, found));
                }
                x += 6.0;
            }
            y += 8.0;
        }
        None
    }

    fn tap_item_at(&mut self, item: ObjectId, local_x: f64, local_y: f64) {
        let point = match self.engine.invoke_by_name(
            item,
            "mapToItem",
            &[Value::Null, Value::from(local_x), Value::from(local_y)],
        ) {
            Ok(Value::Point(p)) => p,
            other => panic!("mapToItem failed: {other:?}"),
        };
        let finger = |event: PointerEvent| {
            event
                .with_source(PointerSource::FINGER)
                .with_id(PointerId(1))
        };
        let now = self.window.now();
        self.window
            .pointer(&finger(PointerEvent::press(point.x, point.y, now)));
        self.settle();
        let now = self.window.now();
        self.window
            .pointer(&finger(PointerEvent::release(point.x, point.y, now)));
        self.settle();
    }

    fn tap_block_link(&mut self, block_text: &str, expected_href: &str) {
        let markdown = self
            .find_named(&format!("spaceBlockText:{block_text}"))
            .unwrap_or_else(|| panic!("no visible spaceBlockText:{block_text}"));
        let html = self.prose_html(markdown);
        let (x, y, href) = self
            .find_link_point(markdown, expected_href)
            .unwrap_or_else(|| {
                panic!(
                    "expected link {expected_href:?} in {block_text:?}; rendered HTML was: {html}"
                )
            });
        assert_eq!(href, expected_href);
        self.tap_item_at(markdown, x, y);
    }

    fn toast_titles(&self) -> Vec<String> {
        Bridge::of(&self.engine)
            .published(&self.engine, "toasts")
            .and_then(|v| v["items"].as_array().cloned())
            .unwrap_or_default()
            .into_iter()
            .filter_map(|item| item["title"].as_str().map(str::to_owned))
            .collect()
    }

    fn clear_toasts(&mut self) {
        let ids: Vec<String> = Bridge::of(&self.engine)
            .published(&self.engine, "toasts")
            .and_then(|v| v["items"].as_array().cloned())
            .unwrap_or_default()
            .into_iter()
            .filter_map(|item| item["id"].as_str().map(str::to_owned))
            .collect();
        for id in ids {
            self.dispatch("toast.dismiss", json!({ "id": id }));
        }
    }
}

#[test]
fn wikilinks_and_page_id_links_render_and_open_live_page() {
    let bare = "[[Roadmap]]";
    let aliased = "[[Roadmap|the plan]]";
    let by_id = format!("[the plan](#{PAGE_ROADMAP})");

    let mut phone = Phone::start(
        "phone-space-links-live",
        vec![
            json!({ "text": bare }),
            json!({ "text": aliased }),
            json!({ "text": by_id }),
        ],
    );

    // 1. Bare wikilink renders an <a href> and tapping it opens Roadmap.
    let bare_md = phone
        .find_named(&format!("spaceBlockText:{bare}"))
        .expect("bare wikilink block");
    let bare_html = phone.prose_html(bare_md);
    assert!(
        bare_html.contains("href=\"hal-c2-space-wiki://Roadmap\">Roadmap</a>"),
        "bare wikilink must render as clickable anchor, got: {bare_html}"
    );
    phone.tap_block_link(bare, "hal-c2-space-wiki://Roadmap");
    assert_eq!(phone.page_id(), PAGE_ROADMAP);
    assert_eq!(phone.view(), "page");

    // 2. Aliased wikilink renders with its label and opens Roadmap.
    phone.open_page(PAGE_HUB);
    let aliased_md = phone
        .find_named(&format!("spaceBlockText:{aliased}"))
        .expect("aliased wikilink block");
    let aliased_html = phone.prose_html(aliased_md);
    assert!(
        aliased_html.contains("href=\"hal-c2-space-wiki://Roadmap\">the plan</a>"),
        "aliased wikilink must render as clickable anchor, got: {aliased_html}"
    );
    phone.tap_block_link(aliased, "hal-c2-space-wiki://Roadmap");
    assert_eq!(phone.page_id(), PAGE_ROADMAP);

    // 3. [label](#pageId) renders as clickable anchor and opens Roadmap.
    phone.open_page(PAGE_HUB);
    let id_md = phone
        .find_named(&format!("spaceBlockText:{by_id}"))
        .expect("pageId link block");
    let id_html = phone.prose_html(id_md);
    let expected_hash = format!("#{PAGE_ROADMAP}");
    assert!(
        id_html.contains(&format!("href=\"{expected_hash}\">the plan</a>")),
        "pageId link must render as clickable anchor, got: {id_html}"
    );
    phone.tap_block_link(&by_id, &expected_hash);
    assert_eq!(phone.page_id(), PAGE_ROADMAP);
}

#[test]
fn dead_and_trashed_links_show_feedback_and_stay_on_current_page() {
    let missing_wiki = "[[Ghost]]";
    let missing_id = format!("[ghost](#{PAGE_MISSING})");
    let trashed_wiki = "[[Old]]";
    let trashed_id = format!("[old](#{PAGE_OLD})");
    let under_trashed_parent = "[[Spec]]";

    let mut phone = Phone::start(
        "phone-space-links-dead",
        vec![
            json!({ "text": missing_wiki }),
            json!({ "text": missing_id }),
            json!({ "text": trashed_wiki }),
            json!({ "text": trashed_id }),
            json!({ "text": under_trashed_parent }),
        ],
    );

    // Missing wikilink -> stays on Hub, shows "Linked page not found".
    phone.tap_block_link(missing_wiki, "hal-c2-space-wiki://Ghost");
    assert_eq!(phone.page_id(), PAGE_HUB);
    assert!(
        phone
            .toast_titles()
            .iter()
            .any(|t| t == "Linked page not found"),
        "expected not-found toast for missing wikilink, got {:?}",
        phone.toast_titles()
    );

    // Missing #pageId -> stays on Hub, shows "Linked page not found".
    phone.clear_toasts();
    phone.tap_block_link(&missing_id, &format!("#{PAGE_MISSING}"));
    assert_eq!(phone.page_id(), PAGE_HUB);
    assert!(
        phone
            .toast_titles()
            .iter()
            .any(|t| t == "Linked page not found"),
        "expected not-found toast for missing #pageId, got {:?}",
        phone.toast_titles()
    );

    // Trashed wikilink -> stays on Hub, shows "Linked page is in the trash".
    phone.clear_toasts();
    phone.tap_block_link(trashed_wiki, "hal-c2-space-wiki://Old");
    assert_eq!(phone.page_id(), PAGE_HUB);
    assert!(
        phone
            .toast_titles()
            .iter()
            .any(|t| t == "Linked page is in the trash"),
        "expected trash toast for trashed wikilink, got {:?}",
        phone.toast_titles()
    );

    // Trashed #pageId -> stays on Hub, shows "Linked page is in the trash".
    phone.clear_toasts();
    phone.tap_block_link(&trashed_id, &format!("#{PAGE_OLD}"));
    assert_eq!(phone.page_id(), PAGE_HUB);
    assert!(
        phone
            .toast_titles()
            .iter()
            .any(|t| t == "Linked page is in the trash"),
        "expected trash toast for trashed #pageId, got {:?}",
        phone.toast_titles()
    );

    // Live page under trashed parent -> stays on Hub, shows "Linked page is in the trash".
    phone.clear_toasts();
    phone.tap_block_link(under_trashed_parent, "hal-c2-space-wiki://Spec");
    assert_eq!(phone.page_id(), PAGE_HUB);
    assert!(
        phone
            .toast_titles()
            .iter()
            .any(|t| t == "Linked page is in the trash"),
        "expected trash toast for descendant of trashed parent, got {:?}",
        phone.toast_titles()
    );
}

#[test]
fn wikilink_inside_code_is_not_rendered_or_opened_as_a_link() {
    let code_only = "``[[Roadmap]]`` is code.";
    let mut phone = Phone::start("phone-space-links-code", vec![json!({ "text": code_only })]);

    let md = phone
        .find_named(&format!("spaceBlockText:{code_only}"))
        .expect("code wikilink block");
    let html = phone.prose_html(md);
    assert!(
        !html.contains("hal-c2-space-wiki://"),
        "code-masked wikilink must not render as an anchor, got: {html}"
    );
    assert!(
        phone.find_link_point(md, "").is_none(),
        "code-masked wikilink must not hit-test as a link"
    );

    phone.tap_item_at(md, 16.0, 10.0);
    assert_eq!(phone.page_id(), PAGE_HUB);
}

#[test]
fn version_screen_blocks_follow_links_including_self_wikilinks() {
    let mut phone = Phone::start(
        "phone-space-links-version",
        vec![json!({ "text": "Current Hub." })],
    );

    let screen = phone.space_screen();
    phone
        .engine
        .invoke_by_name(screen, "showHistory", &[Value::from(PAGE_HUB)])
        .expect("showHistory");
    phone.settle();
    phone.mc.answer(
        &phone.engine,
        "space.page.history",
        Ok(json!({
            "versions": [{
                "version": 1,
                "at": UPDATED,
                "author": { "type": "user" },
            }],
            "nextBefore": -1,
        })),
    );
    phone.settle();

    let open_version_one = |phone: &mut Phone| {
        let screen = phone.space_screen();
        phone
            .engine
            .invoke_by_name(screen, "readVersion", &[Value::from(1)])
            .expect("readVersion");
        phone.settle();
        phone.mc.answer(
            &phone.engine,
            "space.page.version",
            Ok(json!({
                "version": 1,
                "at": UPDATED,
                "title": "Hub",
                "blocks": [
                    { "id": "v-self", "kind": "paragraph", "text": "[[Hub]]" },
                    { "id": "v-other", "kind": "paragraph", "text": "[[Roadmap]]" },
                ],
            })),
        );
        phone.settle();
        assert_eq!(phone.view(), "version");
    };

    // 1. Tapping a self-wikilink by title leaves the version view for the live page.
    open_version_one(&mut phone);
    phone.tap_block_link("[[Hub]]", "hal-c2-space-wiki://Hub");
    assert_eq!(phone.page_id(), PAGE_HUB);
    assert_eq!(
        phone.view(),
        "page",
        "tapping a self-wikilink in a version should return to the live page"
    );

    // 2. Tapping a wikilink to another page opens that page and leaves the version view.
    let screen = phone.space_screen();
    phone
        .engine
        .invoke_by_name(screen, "showHistory", &[Value::from(PAGE_HUB)])
        .expect("showHistory");
    phone.settle();
    phone.mc.answer(
        &phone.engine,
        "space.page.history",
        Ok(json!({
            "versions": [{
                "version": 1,
                "at": UPDATED,
                "author": { "type": "user" },
            }],
            "nextBefore": -1,
        })),
    );
    phone.settle();
    open_version_one(&mut phone);
    phone.tap_block_link("[[Roadmap]]", "hal-c2-space-wiki://Roadmap");
    assert_eq!(phone.page_id(), PAGE_ROADMAP);
    assert_eq!(phone.view(), "page");
}

#[test]
fn generated_block_renders_and_follows_wikilinks_and_page_id_links() {
    let generated_text = format!("[[Roadmap]] and [plan](#{PAGE_ROADMAP})");
    let mut phone = Phone::start(
        "phone-space-links-generated",
        vec![json!({
            "kind": "generated",
            "text": generated_text,
        })],
    );

    let generated = phone
        .find_named("spaceGenerated")
        .expect("spaceGenerated Markdown item");
    let html = phone.prose_html(generated);
    assert!(
        html.contains("href=\"hal-c2-space-wiki://Roadmap\""),
        "generated block must render wikilink as anchor, got: {html}"
    );
    assert!(
        html.contains(&format!("href=\"#{PAGE_ROADMAP}\"")),
        "generated block must render #pageId link as anchor, got: {html}"
    );

    let (x, y, _) = phone
        .find_link_point(generated, "hal-c2-space-wiki://Roadmap")
        .unwrap_or_else(|| panic!("expected wikilink hit point in generated block: {html}"));
    phone.tap_item_at(generated, x, y);
    assert_eq!(phone.page_id(), PAGE_ROADMAP);

    // Return to Hub and follow the #pageId link inside the generated block too.
    phone.open_page(PAGE_HUB);
    let generated = phone
        .find_named("spaceGenerated")
        .expect("spaceGenerated Markdown item");
    let expected_hash = format!("#{PAGE_ROADMAP}");
    let (x, y, _) = phone
        .find_link_point(generated, &expected_hash)
        .unwrap_or_else(|| panic!("expected #pageId hit point in generated block: {html}"));
    phone.tap_item_at(generated, x, y);
    assert_eq!(phone.page_id(), PAGE_ROADMAP);
}
