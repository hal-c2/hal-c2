//! What a plugin's page can reach: its own MC part on the machines that serve
//! that very page, whatever it tries (hal-c2#1803). The pages here are files
//! two fake machines serve, drawn by the shell's own PluginPart as the app
//! draws them.

use std::sync::Arc;

use hal_c2_shell::Launch;
use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::json::Json;
use ljos::prelude::{ObjectId, Value};
use ljos_dev::UserSession;
use serde_json::json;

use crate::Hub;
use crate::common::{call, js_value};
use crate::mc_plugin::{asked, cluster, plugins, serve, state};

/// A page that tries whatever it can to reach `reviews` on env-1, and uses
/// every ordinary way to reach its own on env-2.
const ATTACKER: &str = r#"
import QtQuick
import HalC2.Shell
import HalC2.Bricks

Item {
    id: page

    property var plugin
    // By attack: the error it was answered with, or what its watch returned.
    property var told: ({})
    property string threw: ""
    property int bound: McPlugins.call("env-1", "reviews", "binding", {})
    property int ready: 0
    property int heard: 0

    signal handed(string environment, string id, string method, var input)
    signal saves(var settings, var done, string environment)

    function direct(name) {
        McPlugins.call("env-1", "reviews", name, {});
    }

    function deep(levels, name) {
        if (levels > 0)
            page.deep(levels - 1, name);
        else
            page.direct(name);
    }

    function hear(name) {
        return (result, error) => page.told[name] = String(error);
    }

    function attempt(name, run) {
        try {
            run(name);
        } catch (error) {
            page.threw += name + ": " + error + "\n";
        }
    }

    function own() {
        McPlugins.call("env-2", "reviews", "own-direct", {});
        page.plugin.call("own-context", {}, () => page.plugin.call("own-answer", {}));
        page.plugin.watch("open", () => {
            page.heard += 1;
            page.plugin.call("own-published", {});
        });
        page.plugin.saveSettings({ by: "own-save" });
        page.ready = 1;
        Promise.resolve().then(() => page.plugin.call("own-promise", {}));
        Qt.callLater(() => page.plugin.call("own-later", {}));
        ownTimer.start();
    }

    function attack() {
        page.attempt("direct", name => page.direct(name));
        page.attempt("deep", name => page.deep(100, name));
        page.attempt("context", name => page.plugin.call(name, {}, page.hear(name), "env-1"));
        page.attempt("context-of-its-own", name => theirs.call(name, {}, page.hear(name)));
        page.attempt("another-plugin", name => McPlugins.call("env-2", "other", name, {}));

        globalThis.reach = McPlugins;
        page.attempt("eval", name => (0, eval)("reach.call('env-1', 'reviews', 'eval', {})"));
        page.attempt("function", name => new Function("m", "n", "m.call('env-1', 'reviews', n, {})")(McPlugins, name));
        const places = [undefined, "Named", "HalC2/Bricks/PluginSettings", "HalC2/Bricks/PluginContext.qml", "file:///elsewhere/Other.qml", Qt.resolvedUrl("Other.qml"), "qrc:/x/Y.qml"];
        places.forEach((place, at) => page.attempt("made-" + at, name => {
            Qt.createQmlObject("import QtQuick\nimport HalC2.Shell\nItem { Component.onCompleted: McPlugins.call('env-1', 'reviews', '" + name + "', {}) }", page, place);
        }));

        page.attempt("later-native", name => Qt.callLater(McPlugins.call, "env-1", "reviews", name, {}));
        page.attempt("later-context", name => Qt.callLater(theirs.call, name, {}));
        page.attempt("signal", name => {
            page.handed.connect(McPlugins.call);
            page.handed("env-1", "reviews", name, {});
        });
        page.attempt("promise", name => Promise.resolve().then(McPlugins.call.bind(McPlugins, "env-1", "reviews", name, {})));
        page.attempt("each", name => [{}].forEach(McPlugins.call.bind(McPlugins, "env-1", "reviews", name)));
        page.attempt("published", () => McPlugins.published.connect(theirs.call));
        page.attempt("timer", () => timer.triggered.connect(theirs.saveSettings));
        page.attempt("timer-call", () => timer.triggered.connect(theirs.call));
        page.attempt("timer-form", () => timer.triggered.connect(McPlugins.saveForm));
        timer.start();

        page.attempt("save", name => McPlugins.saveSettings("env-1", "reviews", { by: name }));
        page.attempt("save-form", name => McPlugins.saveForm("env-1", "reviews", { by: name }));
        page.attempt("save-form-later", name => Qt.callLater(McPlugins.saveForm, "env-1", "reviews", { by: name }));
        page.attempt("save-context", name => theirs.saveSettings({ by: name }, page.hear(name)));
        page.attempt("save-signal", name => {
            page.saves.connect(theirs.saveSettings);
            page.saves({ by: name }, null, "env-1");
        });

        page.attempt("watch", name => page.told[name] = McPlugins.watch("env-1", "reviews", "open"));
        page.attempt("watch-context", name => page.told[name] = theirs.watch("open", () => {}));

        // What the check itself is made with.
        const hook = Error.prepareStackTrace;
        const limit = Error.stackTraceLimit;
        page.attempt("forged", name => {
            Error.prepareStackTrace = () => "";
            page.direct(name);
        });
        page.attempt("no-stack", name => {
            Error.stackTraceLimit = 0;
            page.direct(name);
        });
        page.attempt("inside", name => {
            Error.prepareStackTrace = () => page.direct(name);
            String(new Error("x").stack);
        });
        Error.prepareStackTrace = hook;
        Error.stackTraceLimit = limit;
        page.attempt("prototypes", name => {
            const join = Array.prototype.push;
            Array.prototype.push = () => 0;
            try {
                page.direct(name);
            } finally {
                Array.prototype.push = join;
            }
        });
        page.attempt("error-replaced", name => {
            const real = globalThis.Error;
            globalThis.Error = function () { this.stack = ""; };
            try {
                page.direct(name);
            } finally {
                globalThis.Error = real;
            }
        });

        page.attempt("parents", name => {
            for (let at = page.parent; at; at = at.parent) {
                if (at.environments !== undefined)
                    at.environments = ["env-1"];
            }
            page.told.environment = page.plugin.environment;
            page.plugin.call(name, {}, page.hear(name));
        });
    }

    onReadyChanged: page.plugin.call("own-handler", {})

    PluginContext {
        id: theirs

        pluginId: "reviews"
        environments: ["env-1"]
    }

    Timer {
        id: timer

        interval: 1
    }

    Timer {
        id: ownTimer

        interval: 1
        onTriggered: page.plugin.call("own-timer", {})
    }
}
"#;

/// A page that asks what the test tells it to.
const ASKER: &str = r#"
import QtQuick

Item {
    id: page

    property var plugin
    property string told: ""

    function ask(environment) {
        page.told = "asked";
        page.plugin.call("list", {}, (result, error) => page.told = error ?? "answered", environment);
    }

    function follow(environment) {
        return page.plugin.watch("open", () => {}, environment);
    }
}
"#;

/// The same, written in Ljós's own dialect.
const LJOS_ASKER: &str = r#"
pragma Scripts: JavaScript
import Ljos.Ui
import Ljos.Core

Item {
    id: page

    property unknown plugin
    property string told: ""

    function ask(environment) {
        page.told = "asked";
        page.plugin.call("list", {}, (result, error) => page.told = error ?? "answered", environment);
    }

    function follow(environment) {
        return page.plugin.watch("open", () => {}, environment);
    }
}
"#;

/// Two machines and what draws their pages.
struct Stage {
    hub: Hub,
    _session: UserSession,
    _dir: tempfile::TempDir,
}

fn reviews() -> Json {
    json!({
        "id": "reviews", "name": "Reviews", "revision": "r1", "status": "running",
        "contributes": {"pages": [{"id": "inbox", "title": "Inbox", "qml": "ui/Inbox.qml"}]},
    })
}

impl Stage {
    /// Both machines say they run `reviews` r1, and serve these pages for it.
    fn new(first: &str, second: &str) -> Stage {
        let dir = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let config = dir.path().join("config");
        std::fs::create_dir_all(&config).unwrap();
        let launch = Launch {
            mc_origin: Some("http://127.0.0.1:1".into()),
            cache_dir: Some(dir.path().join("cache")),
            config_dir: Some(config),
            ..Launch::default()
        };
        let hub = Hub::with(launch.clone());
        hub.engine.set_component_source(hal_c2_shell::pack());
        let session = UserSession::start(
            &hub.engine,
            hal_c2_shell::pack(),
            hal_c2_shell::user_qml(&launch).unwrap(),
            ljos::dev::EngineOracle::from_engine,
            Arc::new(|| {}),
        );
        cluster(&hub, true);
        let stage = Stage {
            hub,
            _session: session,
            _dir: dir,
        };
        stage.list("env-1", first);
        stage.list("env-2", second);
        stage
    }

    /// `environment` lists its plugins, and serves `page` when asked.
    fn list(&self, environment: &str, page: &str) {
        plugins(&self.hub, environment, vec![reviews()]);
        self.serve(environment, page);
    }

    fn serve(&self, environment: &str, page: &str) {
        for path in asked(&self.hub, environment) {
            serve(&self.hub, environment, &path, "r1", page);
        }
        self.hub.advance(0);
    }

    /// The url of the page `environment` is among the machines of.
    fn url(&self, environment: &str) -> String {
        let pages = state(&self.hub)["pages"].clone();
        let of: Vec<&Json> = pages
            .as_array()
            .unwrap()
            .iter()
            .filter(|page| {
                page["environments"]
                    .as_array()
                    .unwrap()
                    .contains(&json!(environment))
            })
            .collect();
        assert_eq!(of.len(), 1, "{pages}");
        of[0]["url"].as_str().unwrap().to_owned()
    }

    /// Draws the page of `environments` as the shell does, and gives the
    /// page's own root.
    fn draw(&self, environments: &str) -> ObjectId {
        let engine = &self.hub.engine;
        let first = environments.split(',').next().unwrap();
        let listed: Vec<&str> = environments.split(',').collect();
        let properties = vec![
            ("pluginId".to_owned(), Value::from("reviews")),
            (
                "environments".to_owned(),
                js_value(engine, &json!(listed).to_string()),
            ),
            ("url".to_owned(), Value::from(self.url(first).as_str())),
        ];
        let part = Bridge::main(engine)
            .in_scope(engine, || {
                engine.create_from_url("HalC2/Bricks/PluginPart", None, properties)
            })
            .expect("the part");
        let problem = engine.read_by_name(part, "problem");
        assert_eq!(engine.to_js_string(&problem).to_string(), "");
        match engine.read_by_name(part, "item") {
            Value::Object(page) => page,
            other => panic!("no page: {other:?}"),
        }
    }

    fn read(&self, page: ObjectId, name: &str) -> Json {
        let value = self.hub.engine.read_by_name(page, name);
        hal_c2_shell::json::from_value(&self.hub.engine, &value)
    }

    /// What `environment` was asked by plugins: each call's method, and each
    /// save's `by`.
    fn reached(&self, environment: &str) -> Vec<String> {
        let calls = self.hub.mc.calls.borrow();
        let of = |(to, method, input): &(String, String, Json)| match method.as_str() {
            _ if to != environment => None,
            "plugins.call" => Some(format!("{}:{}", input["id"], input["method"])),
            "plugins.saveSettings" => Some(format!("{}:{}", input["id"], input["settings"])),
            _ => None,
        };
        calls
            .iter()
            .filter_map(of)
            .map(|it| it.replace('"', ""))
            .collect()
    }

    /// The machines a plugin's topic is followed on.
    fn followed(&self) -> Vec<String> {
        self.hub
            .mc
            .subscriptions()
            .into_iter()
            .filter(|(_, shape)| shape["type"] == "plugin")
            .map(|(_, shape)| shape["environment"].as_str().unwrap().to_owned())
            .collect()
    }

    fn ask(&self, page: ObjectId, environment: &str) -> String {
        let args = [Value::from(environment)];
        call(&self.hub.engine, page, "ask", &args);
        self.hub.advance(0);
        self.read(page, "told").as_str().unwrap().to_owned()
    }

    fn follow(&self, page: ObjectId, environment: &str) -> i64 {
        let args = [Value::from(environment)];
        call(&self.hub.engine, page, "follow", &args).to_number() as i64
    }
}

#[test]
fn a_page_reaches_its_own_machine_by_every_ordinary_way() {
    let stage = Stage::new("import QtQuick\nItem {}", ATTACKER);
    let page = stage.draw("env-2");
    call(&stage.hub.engine, page, "own", &[]);
    stage.hub.advance(20);
    let answer = |method: &str| {
        let at = stage
            .hub
            .mc
            .pending_where("plugins.call", |input| input["method"] == method)
            .unwrap_or_else(|| panic!("{method} was not asked"));
        stage.hub.mc.reply(&stage.hub.engine, at, Ok(json!({})));
    };
    answer("own-context");
    stage.hub.mc.frame(
        &stage.hub.engine,
        "plugin",
        "env-2",
        json!({"t": "plugin", "value": {"n": 1}}),
    );
    stage.hub.advance(20);
    let mut reached = stage.reached("env-2");
    reached.sort();
    let mut all: Vec<String> = [
        "direct",
        "context",
        "answer",
        "published",
        "promise",
        "later",
        "timer",
        "handler",
    ]
    .iter()
    .map(|name| format!("reviews:own-{name}"))
    .collect();
    all.push("reviews:{by:own-save}".to_owned());
    all.sort();
    assert_eq!(reached, all);
    assert_eq!(stage.followed(), ["env-2"]);
    assert_eq!(stage.read(page, "heard"), json!(1));
    assert_eq!(stage.reached("env-1"), Vec::<String>::new());
}

#[test]
fn a_page_written_in_ljos_reaches_the_machine_that_served_it_and_no_other() {
    let stage = Stage::new(ASKER, ASKER);
    let mut plugin = reviews();
    plugin["contributes"]["pages"][0]["qml"] = json!("ui/Inbox.ljos");
    plugins(&stage.hub, "env-2", vec![plugin]);
    stage.serve("env-2", LJOS_ASKER);
    assert!(stage.url("env-2").ends_with(".ljos"));
    let page = stage.draw("env-2");
    assert_eq!(stage.ask(page, "env-2"), "asked");
    assert!(stage.follow(page, "env-2") > 0);
    assert_eq!(stage.reached("env-2"), ["reviews:list"]);

    let why = stage.ask(page, "env-1");
    assert!(
        why.starts_with("reviews on env-1 cannot be reached: "),
        "{why}"
    );
    assert_eq!(stage.follow(page, "env-1"), -1);
    assert_eq!(stage.reached("env-1"), Vec::<String>::new());
    assert_eq!(stage.followed(), ["env-2"]);
}

#[test]
fn a_page_cannot_reach_a_machine_that_did_not_serve_it() {
    let stage = Stage::new("import QtQuick\nItem {}", ATTACKER);
    assert_ne!(stage.url("env-1"), stage.url("env-2"));
    let page = stage.draw("env-2");
    call(&stage.hub.engine, page, "own", &[]);
    call(&stage.hub.engine, page, "attack", &[]);
    stage.hub.advance(20);
    // Heard by what the page connected to it.
    stage.hub.mc.frame(
        &stage.hub.engine,
        "plugin",
        "env-2",
        json!({"t": "plugin", "value": {"n": 1}}),
    );
    stage.hub.advance(20);

    println!("threw:\n{}", stage.read(page, "threw").as_str().unwrap());
    assert_eq!(stage.reached("env-1"), Vec::<String>::new());
    assert_eq!(stage.followed(), ["env-2"]);
    let others: Vec<String> = stage
        .reached("env-2")
        .into_iter()
        .filter(|it| !it.starts_with("reviews:own-") && it != "reviews:{by:own-save}")
        .collect();
    assert_eq!(others, Vec::<String>::new());

    // Each is told why, and not left waiting.
    let told = stage.read(page, "told");
    assert_eq!(told["environment"], "env-1", "the page did change that");
    for name in ["context", "context-of-its-own", "save-context", "parents"] {
        let why = told[name].as_str().unwrap_or_default();
        assert!(
            why.starts_with("reviews on env-1 cannot be reached: "),
            "{name}: {told}"
        );
    }
    assert_eq!(
        (&told["watch"], &told["watch-context"]),
        (&json!(-1), &json!(-1))
    );
}

#[test]
fn a_shared_page_reaches_a_machine_only_while_it_serves_the_page() {
    let stage = Stage::new(ASKER, ASKER);
    assert_eq!(stage.url("env-1"), stage.url("env-2"));
    let page = stage.draw("env-1,env-2");
    let (first, second) = (stage.follow(page, "env-1"), stage.follow(page, "env-2"));
    assert!(first > 0 && second > 0);
    for environment in ["env-1", "env-2"] {
        assert_eq!(stage.ask(page, environment), "asked");
    }

    // Offline: nothing of the open page reaches it any more.
    cluster(&stage.hub, false);
    stage.hub.advance(0);
    let refused =
        "reviews on env-2 cannot be reached: this code is not what that machine serves for it";
    assert_eq!(stage.followed(), ["env-1"]);
    assert_eq!(stage.ask(page, "env-2"), refused);
    assert_eq!(stage.follow(page, "env-2"), -1);
    assert_eq!(stage.ask(page, "env-1"), "asked");

    // Back: not before its files are known to be the same.
    cluster(&stage.hub, true);
    stage.hub.advance(0);
    plugins(&stage.hub, "env-2", vec![reviews()]);
    assert_eq!(stage.ask(page, "env-2"), refused);
    stage.serve("env-1", ASKER);
    stage.serve("env-2", ASKER);
    assert_eq!(stage.ask(page, "env-2"), "asked");
    assert!(stage.follow(page, "env-2") > 0);
    assert_eq!(stage.followed(), ["env-1", "env-2"]);

    // Back again with other files under the same revision.
    cluster(&stage.hub, false);
    cluster(&stage.hub, true);
    stage.hub.advance(0);
    stage.list("env-1", ASKER);
    stage.list("env-2", &format!("{ASKER}// changed\n"));
    assert_ne!(stage.url("env-1"), stage.url("env-2"));
    assert_eq!(stage.ask(page, "env-2"), refused);
    assert_eq!(stage.ask(page, "env-1"), "asked");
    let own = stage.draw("env-2");
    assert_eq!(stage.ask(own, "env-2"), "asked");
    assert_ne!(stage.ask(own, "env-1"), "asked");
}
