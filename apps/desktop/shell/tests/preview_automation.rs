//! The app's preview automation host and the browser's pages: each page
//! showing a thread's tab is the agent's to drive, whatever order its tab
//! and its previews come in.

mod common;

use std::rc::Rc;

use common::{Scene, compile, engine, read, shell, text};
use hal_c2_shell::controllers::preview_automation;
use hal_c2_shell::mc::Disconnected;
use hal_c2_shell::preview_automation::script;
use hal_c2_shell::thread_view::previews::ThreadPreviews;
use ljos::App;
use ljos::prelude::Value;
use serde_json::{Value as Json, json};

const MAIN: &str = r#"
import QtQuick
import HalC2.Shell
Item {
    id: root
    property var previews: null
    BrowserPage { tabId: "tab-1"; previews: root.previews }
}
"#;

/// BrowserPanel's page took its tab id before its `source: Panel.previews`
/// resolved, and was never handed to the host: every agent's action in the
/// tab timed out unregistered.
#[test]
fn a_page_whose_previews_come_after_its_tab_is_driven() {
    let (engine, root) = shell(MAIN, Rc::new(Disconnected::default()));
    // What the page and the controllers left for later runs as frames go.
    let mut scene = Scene::new(&engine, root, (400.0, 300.0));
    scene.settle();
    let host = preview_automation::host(&engine).expect("the app has a browser host");
    assert!(!host.has_page("tab-1"), "a page with no thread is no one's");

    let previews = ThreadPreviews::create(
        &engine,
        None,
        Rc::new(Disconnected::default()),
        |_, _, _, _| {},
        |_, _| {},
    )
    .expect("the previews are made");
    ThreadPreviews::update(&engine, previews, |p| {
        p.set_thread("env-1", "thread-1", "mc-1")
    });
    engine
        .write_by_name(root, "previews", Value::Object(previews))
        .unwrap();
    scene.settle();
    assert!(
        host.has_page("tab-1"),
        "the page is the agent's once it has a thread"
    );
}

/// BrowserPanel's cue reads `PreviewAutomation.activity[tabId]`. Until an
/// agent acted in some tab, `activity` was undefined, so every preview tab
/// that opened threw a TypeError (#1644). It is an empty map from the start.
#[test]
fn the_activity_is_an_empty_map_before_any_agent_acts() {
    const CUE: &str = r#"
import QtQuick
import HalC2.Shell
Item {
    property string tabId: ""
    readonly property var entry: PreviewAutomation.activity[tabId] ?? null
    readonly property string kind: typeof PreviewAutomation.activity
    readonly property int tabs: Object.keys(PreviewAutomation.activity ?? {}).length
}
"#;
    let engine = engine(
        compile(&[("Main", CUE)], &[]),
        Rc::new(Disconnected::default()),
    );
    let root = hal_c2_shell::bridge::Bridge::main(&engine)
        .in_scope(&engine, || engine.create_from_url("Main", None, Vec::new()))
        .expect("Main is made");
    let mut scene = Scene::new(&engine, root, (400.0, 300.0));
    scene.settle();
    // A binding runs when it is first read, as BrowserPanel's cue is when
    // it is drawn: read it with an empty id first, then with the tab's
    // own, and only then take what it logged.
    let empty_id = matches!(read(&engine, root, "entry"), Value::Null);
    engine
        .write_by_name(root, "tabId", Value::from("browser:tab-1"))
        .unwrap();
    scene.settle();
    let tab_id = matches!(read(&engine, root, "entry"), Value::Null);
    let kind = text(&engine, root, "kind");
    let tabs = read(&engine, root, "tabs").to_number();
    let errors: Vec<String> = engine
        .take_warnings()
        .into_iter()
        .filter(|w| w.contains("activity") || w.contains("TypeError"))
        .collect();
    // All at once, so a failure shows what the cue read and what it logged.
    let seen = (kind, tabs, empty_id && tab_id, errors);
    assert_eq!(seen, ("object".to_owned(), 0.0, true, Vec::<String>::new()));
}

/// As much of a page as a click at a point needs: one button with a label
/// in it, which the point is on. As in Chromium, a disabled control's
/// `click()` sends no event, and its label's own reaches the button.
const BUTTON_PAGE: &str = r#"
function page(does) {
    var listeners = [], heard = [];
    function deliver(target) {
        if (does.stops) return;
        listeners.slice().forEach(function (f) { f({ isTrusted: false, target: target }); });
        heard.push("click");
    }
    function element(tag, parent) {
        return {
            tagName: tag, disabled: false,
            closest: function () { return this.disabled ? this : parent ? parent.closest() : null; },
            contains: function (other) { return other === this; },
            getBoundingClientRect: function () { return { left: 0, top: 0, width: 20, height: 40 }; },
            dispatchEvent: function (e) {
                heard.push(e.type);
                if (e.type === "mousedown" && does.pressDisables) button.disabled = true;
            },
            focus: function () {},
            click: function () { if (!this.disabled) deliver(this); }
        };
    }
    var button = element("BUTTON", null), label = element("SPAN", button);
    button.disabled = !!does.disabled;
    return {
        window: {},
        document: {
            elementFromPoint: function () { return does.onLabel ? label : button; },
            addEventListener: function (_, f) { listeners.push(f); },
            removeEventListener: function (_, f) {
                listeners = listeners.filter(function (l) { return l !== f; });
            }
        },
        MouseEvent: function (type) { this.type = type; },
        heard: function () { return heard.join(" "); }
    };
}
"#;

/// A click by script at (10, 20) on a [`BUTTON_PAGE`] that `does` what it
/// says: the runtime's answer, and the mouse events the page's handlers got.
fn click_by_script(does: Json) -> (Json, Json) {
    let at = json!({"x": 10, "y": 20});
    let (aim, click) = (
        script::call("clickTarget", &at),
        script::call("clickScript", &at),
    );
    let source = format!(
        r#"(function () {{
{BUTTON_PAGE}
var does = {does}, on = page(does);
(function (window, document, MouseEvent) {{ return ({aim}); }})(on.window, on.document, on.MouseEvent);
if (does.navigates) on = page({{ disabled: true }});
var answer = (function (window, document, MouseEvent) {{ return ({click}); }})(on.window, on.document, on.MouseEvent);
return JSON.stringify({{ answer: JSON.parse(answer), heard: on.heard() }});
}})()"#
    );
    let engine = App::new("test").build_engine();
    let said = engine
        .eval_js(&source)
        .expect("the runtime runs")
        .to_js_string();
    let mut said: Json = serde_json::from_str(&said).expect("the runtime answers JSON");
    (said["answer"].take(), said["heard"].take())
}

/// The agent was told it had clicked a disabled button (#3930), and a click
/// on such a button's label ran its handler. As with a user's click, the page
/// hears nothing, not even the press.
#[test]
fn a_click_by_script_on_a_disabled_button_says_it_is_disabled() {
    for on_label in [false, true] {
        let (answer, heard) = click_by_script(json!({"disabled": true, "onLabel": on_label}));
        assert_eq!(
            answer,
            json!({"ok": false, "kind": "error",
                   "reason": "the element at (10, 20) is disabled, so it took no click"}),
            "on its label: {on_label}"
        );
        assert_eq!(heard, "", "on its label: {on_label}");
    }
}

/// A click that arrives is one, and one that is missing though the button
/// was not disabled when it was aimed at is not blamed on that.
#[test]
fn a_click_by_script_is_called_disabled_for_no_other_reason() {
    let (pressed, clicked) = ("mousedown mouseup", "mousedown mouseup click");
    for (does, heard) in [
        (json!({}), clicked),
        (json!({"onLabel": true}), clicked),
        (json!({"stops": true}), pressed),
        (json!({"pressDisables": true}), pressed),
        (json!({"navigates": true}), pressed),
    ] {
        assert_eq!(
            click_by_script(does.clone()),
            (
                json!({"ok": true, "value": {"x": 10, "y": 20}}),
                json!(heard)
            ),
            "{does}"
        );
    }
}
