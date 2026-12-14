//! Settings → Integrations → AWS (`awsSettings`).

use std::cell::RefCell;
use std::rc::Rc;

use hal_c2_shell::bridge::Bridge;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::page::{answer, count, failure, hub_with, last, open, toasts};

const SECTION: &str = "/settings/integrations";

fn connection(id: &str, name: &str, kind: &str) -> serde_json::Value {
    json!({
        "id": id, "name": name, "type": kind, "profile": null, "region": null,
        "roleArn": null, "externalId": null, "source": null, "keysSet": false,
        "accountId": null, "arn": null, "verifiedAt": null, "error": null,
    })
}

fn status_of(connections: Vec<serde_json::Value>) -> serde_json::Value {
    json!({
        "connections": connections,
        "profiles": [{"name": "prod", "sso": true, "region": "eu-west-1", "accountId": null,
                      "role": null, "sourceProfile": null, "keys": false}],
        "signIn": null,
    })
}

fn frame(connections: Vec<serde_json::Value>) -> serde_json::Value {
    json!({"t": "aws", "status": status_of(connections)})
}

fn opened() -> Hub {
    let hub = hub_with(json!({"settings": {}}));
    open(&hub, SECTION);
    hub
}

fn loaded() -> Hub {
    let hub = opened();
    hub.mc.frame(&hub.engine, "aws", "", frame(vec![]));
    hub
}

fn state(hub: &Hub) -> serde_json::Value {
    hub.published("awsSettings")
}

fn follows_aws(hub: &Hub) -> bool {
    hub.mc
        .subscriptions()
        .iter()
        .any(|(_, s)| s["type"] == "aws")
}

#[test]
fn aws_is_followed_only_while_its_section_shows() {
    let hub = hub_with(json!({"settings": {}}));
    assert_eq!(state(&hub), json!({"open": false}));
    assert!(!follows_aws(&hub));
    open(&hub, SECTION);
    assert!(follows_aws(&hub));
    assert_eq!(state(&hub)["loaded"], false);
    hub.mc.frame(
        &hub.engine,
        "aws",
        "",
        frame(vec![connection("base", "Base", "default")]),
    );
    let shown = state(&hub);
    assert_eq!(shown["loaded"], true);
    assert_eq!(shown["editable"], true);
    assert_eq!(shown["connections"][0]["name"], "Base");
    assert_eq!(shown["profiles"][0]["name"], "prod");
    assert_eq!(shown["signIn"], serde_json::Value::Null);

    hub.dispatch("settings.navigate", json!({"to": "/settings/general"}));
    assert_eq!(state(&hub), json!({"open": false}));
    assert!(!follows_aws(&hub));
}

#[test]
fn a_keys_connection_is_saved_then_given_its_keys_which_are_never_published() {
    let hub = opened();
    // Nothing is sent until AWS is followed.
    hub.dispatch(
        "awsSettings.save",
        json!({"connection": {"name": "Prod keys", "type": "keys"}}),
    );
    assert_eq!(count(&hub, "integrations.aws.save"), 0);
    hub.mc.frame(&hub.engine, "aws", "", frame(vec![]));

    // Half a key is refused before anything is sent.
    hub.dispatch(
        "awsSettings.save",
        json!({"connection": {"name": "Prod keys", "type": "keys"}, "accessKeyId": "AKIAEXAMPLE0000000"}),
    );
    assert_eq!(count(&hub, "integrations.aws.save"), 0);
    assert_eq!(
        state(&hub)["error"],
        "Enter both the access key ID and the secret access key."
    );

    hub.dispatch(
        "awsSettings.save",
        json!({
            "connection": {"name": " Prod keys ", "type": "keys", "region": "", "roleArn": "  "},
            "accessKeyId": " AKIAEXAMPLE0000000 ",
            "secretAccessKey": "s3cret",
        }),
    );
    assert_eq!(state(&hub)["pending"], "save");
    assert_eq!(
        last(&hub, "env-1", "integrations.aws.save"),
        json!({"connection": {"name": "Prod keys", "type": "keys"}})
    );
    let shown = state(&hub).to_string();
    assert!(!shown.contains("s3cret") && !shown.contains("AKIAEXAMPLE"));

    let saved = connection("prod-keys", "Prod keys", "keys");
    answer(
        &hub,
        "env-1",
        "integrations.aws.save",
        Ok(json!({"id": "prod-keys", "status": status_of(vec![saved.clone()])})),
    );
    assert_eq!(state(&hub)["pending"], "saveKeys");
    assert_eq!(state(&hub)["pendingId"], "prod-keys");
    assert_eq!(
        last(&hub, "env-1", "integrations.aws.saveKeys"),
        json!({"id": "prod-keys", "accessKeyId": "AKIAEXAMPLE0000000", "secretAccessKey": "s3cret"})
    );
    let mut set = saved;
    set["keysSet"] = json!(true);
    answer(
        &hub,
        "env-1",
        "integrations.aws.saveKeys",
        Ok(status_of(vec![set])),
    );
    let shown = state(&hub);
    assert_eq!(shown["pending"], "");
    assert_eq!(shown["connections"][0]["keysSet"], true);
    assert!(!shown.to_string().contains("s3cret"));
}

#[test]
fn a_refusal_is_the_error_and_a_newer_status_beats_the_answer() {
    let hub = hub_with(json!({"settings": {}}));
    open(&hub, SECTION);
    let base = connection("base", "Base", "default");
    let mut role = connection("billing-role", "Billing role", "assumeRole");
    role["source"] = json!("base");
    hub.mc.frame(
        &hub.engine,
        "aws",
        "",
        frame(vec![base.clone(), role.clone()]),
    );
    assert_eq!(
        state(&hub)["connections"][0]["usedBy"],
        json!(["Billing role"])
    );

    hub.dispatch("awsSettings.remove", json!({"id": "base"}));
    // One change at a time.
    hub.dispatch("awsSettings.verify", json!({"id": "base"}));
    assert_eq!(count(&hub, "integrations.aws.verify"), 0);
    answer(
        &hub,
        "env-1",
        "integrations.aws.remove",
        Err(failure(
            "Billing role takes on its role with base; change that first.",
        )),
    );
    let shown = state(&hub);
    assert_eq!(
        shown["error"],
        "Billing role takes on its role with base; change that first."
    );
    assert_eq!(shown["connections"].as_array().map(Vec::len), Some(2));

    hub.dispatch("awsSettings.remove", json!({"id": "billing-role"}));
    // The MC's push comes before the call's answer, and is the newer.
    hub.mc
        .frame(&hub.engine, "aws", "", frame(vec![base.clone(), role]));
    answer(
        &hub,
        "env-1",
        "integrations.aws.remove",
        Ok(status_of(vec![base])),
    );
    let shown = state(&hub);
    assert_eq!(shown["pending"], "");
    assert_eq!(shown["connections"].as_array().map(Vec::len), Some(2));
}

#[test]
fn verifying_leaves_its_outcome_to_the_connection() {
    let hub = loaded();
    hub.dispatch("awsSettings.verify", json!({"id": "prod"}));
    assert_eq!(state(&hub)["pending"], "verify");
    answer(
        &hub,
        "env-1",
        "integrations.aws.verify",
        Err(failure("Prod: sign in again")),
    );
    let shown = state(&hub);
    assert_eq!(shown["pending"], "");
    assert_eq!(shown["error"], "");
}

#[test]
fn a_sign_in_shows_its_code_which_goes_to_the_clipboard() {
    let hub = loaded();
    let copied = Rc::new(RefCell::new(Vec::<String>::new()));
    let sink = copied.clone();
    Bridge::of(&hub.engine).set_clipboard_writer(&hub.engine, move |text| {
        sink.borrow_mut().push(text.to_owned());
        true
    });
    // No code yet: nothing to copy.
    hub.dispatch("awsSettings.copyCode", json!({}));
    assert!(copied.borrow().is_empty());

    hub.dispatch("awsSettings.signIn", json!({"id": "prod"}));
    assert_eq!(state(&hub)["pending"], "signIn");
    answer(
        &hub,
        "env-1",
        "integrations.aws.signIn",
        Ok(
            json!({"connection": "prod", "profile": "prod", "status": "starting",
                  "url": null, "code": null, "error": null}),
        ),
    );
    assert_eq!(state(&hub)["signIn"]["status"], "starting");
    let mut waiting = status_of(vec![connection("prod", "Prod", "profile")]);
    waiting["signIn"] = json!({"connection": "prod", "profile": "prod", "status": "waiting",
                               "url": "https://device.sso.aws/", "code": "ABCD-EFGH", "error": null});
    hub.mc.frame(
        &hub.engine,
        "aws",
        "",
        json!({"t": "aws", "status": waiting}),
    );
    assert_eq!(state(&hub)["signIn"]["code"], "ABCD-EFGH");
    hub.dispatch("awsSettings.copyCode", json!({}));
    assert_eq!(*copied.borrow(), ["ABCD-EFGH"]);
    assert!(toasts(&hub).iter().any(|(t, _)| t == "Device code copied"));
}

#[test]
fn a_failed_follow_says_why_and_retry_follows_again() {
    let hub = loaded();
    hub.mc.frame(
        &hub.engine,
        "aws",
        "",
        json!({"t": "error", "reason": "AWS is down"}),
    );
    let shown = state(&hub);
    assert_eq!(shown["failed"], true);
    assert_eq!(shown["error"], "AWS is down");
    assert_eq!(shown["loaded"], false);
    assert!(!follows_aws(&hub));
    hub.dispatch("awsSettings.forgetKeys", json!({"id": "prod-keys"}));
    assert_eq!(count(&hub, "integrations.aws.forgetKeys"), 0);
    hub.dispatch("awsSettings.retry", json!({}));
    assert!(follows_aws(&hub));
    assert_eq!(state(&hub)["failed"], false);
}

// -- Order: the answers and pushes may come in any order -------------------

const METHODS: [&str; 6] = [
    "integrations.aws.save",
    "integrations.aws.remove",
    "integrations.aws.saveKeys",
    "integrations.aws.forgetKeys",
    "integrations.aws.verify",
    "integrations.aws.signIn",
];

#[derive(Clone, Debug)]
enum Step {
    Push(bool),
    Save(bool),
    Call(&'static str),
    Answer(bool),
    Fail,
    Retry,
    Leave,
    Enter,
}

fn step() -> impl Strategy<Value = Step> {
    prop_oneof![
        any::<bool>().prop_map(Step::Push),
        any::<bool>().prop_map(Step::Save),
        prop_oneof![
            Just("remove"),
            Just("forgetKeys"),
            Just("verify"),
            Just("signIn")
        ]
        .prop_map(Step::Call),
        any::<bool>().prop_map(Step::Answer),
        Just(Step::Fail),
        Just(Step::Retry),
        Just(Step::Leave),
        Just(Step::Enter),
    ]
}

proptest! {
    /// Whatever the order of pushes, answers and visits, a call shows as
    /// pending only while one is unanswered, a page that is left shows
    /// nothing, a failed follow is never also loaded, and no key typed is
    /// ever published.
    #[test]
    fn pending_means_a_call_is_unanswered(steps in proptest::collection::vec(step(), 1..24)) {
        let hub = opened();
        let mut shown = true;
        let keys = connection("prod-keys", "Prod keys", "keys");
        for step in steps {
            match step {
                Step::Push(listed) => {
                    let connections = if listed { vec![keys.clone()] } else { vec![] };
                    hub.mc.frame(&hub.engine, "aws", "", frame(connections));
                }
                Step::Save(with_keys) => {
                    let mut payload = json!({"connection": {"name": "Prod keys", "type": "keys"}});
                    if with_keys {
                        payload["accessKeyId"] = json!("AKIAEXAMPLE0000000");
                        payload["secretAccessKey"] = json!("s3cret");
                    }
                    hub.dispatch("awsSettings.save", payload);
                }
                Step::Call(name) => hub.dispatch(&format!("awsSettings.{name}"), json!({"id": "prod-keys"})),
                Step::Answer(ok) => {
                    for method in METHODS {
                        if let Some(i) = hub.mc.pending_on("env-1", method) {
                            let result = if !ok {
                                Err(failure("no"))
                            } else if method.ends_with(".save") {
                                Ok(json!({"id": "prod-keys", "status": status_of(vec![keys.clone()])}))
                            } else if method.ends_with(".signIn") {
                                Ok(json!({"connection": "prod-keys", "profile": "p", "status": "starting",
                                          "url": null, "code": null, "error": null}))
                            } else {
                                Ok(status_of(vec![keys.clone()]))
                            };
                            hub.mc.reply(&hub.engine, i, result);
                        }
                    }
                }
                Step::Fail => hub.mc.frame(&hub.engine, "aws", "", json!({"t": "error", "reason": "down"})),
                Step::Retry => hub.dispatch("awsSettings.retry", json!({})),
                Step::Leave => {
                    hub.dispatch("settings.navigate", json!({"to": "/settings/general"}));
                    shown = false;
                }
                Step::Enter => {
                    open(&hub, SECTION);
                    shown = true;
                }
            }
            let now = state(&hub);
            prop_assert!(!now.to_string().contains("s3cret"));
            if !shown {
                prop_assert_eq!(now, json!({"open": false}));
                continue;
            }
            let in_flight = METHODS.iter().any(|m| hub.mc.pending_on("env-1", m).is_some());
            if now["pending"].as_str().is_some_and(|p| !p.is_empty()) {
                prop_assert!(in_flight);
            }
            prop_assert!(!(now["loaded"] == true && now["failed"] == true));
        }
    }
}
