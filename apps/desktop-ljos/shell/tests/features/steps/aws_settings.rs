//! Settings → Integrations → AWS (`awsSettings`): the @desktop scenarios of
//! features/flows/capabilities.feature, Rule "The environment keeps its AWS
//! connections beside Slack". The MC fakes HalC2.Aws: `integrations.aws.*`
//! keep connections and their keys (its secret store) as aws.ex does, an
//! SSO sign-in waits on its device code until the scenario confirms it, and
//! the status goes to `aws` watchers on every change.

use std::collections::HashMap;

use serde_json::{Value, json};

use crate::expect;
use crate::fake_mc::{FakeMc, Rpc};
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::steps::integrations_settings::open_integrations;
use crate::world::World;

const ACCOUNT: &str = "111111111111";
const ACCESS_KEY_ID: &str = "AKIADESKTOPEXAMPLE01";
const SECRET: &str = "desktop-secret-access-key";
const DEVICE_URL: &str = "https://device.sso.us-east-1.amazonaws.com/";
const DEVICE_CODE: &str = "WXYZ-ABCD";

/// HalC2.Aws on the MC.
#[derive(Default)]
struct FakeAws {
    connections: Vec<Value>,
    /// The secret store's access keys, by connection id.
    keys: HashMap<String, (String, String)>,
    /// The SSO profiles in the MC's AWS config.
    profiles: Vec<String>,
    /// Profiles whose SSO session is live.
    signed_in: Vec<String>,
    sign_in: Option<Value>,
}

impl FakeAws {
    fn status(&self) -> Value {
        let connections: Vec<Value> = self
            .connections
            .iter()
            .map(|c| {
                let mut c = c.clone();
                c["keysSet"] = json!(self.keys.contains_key(&text(&c["id"])));
                c
            })
            .collect();
        let profiles: Vec<Value> = self
            .profiles
            .iter()
            .map(|name| {
                json!({"name": name, "sso": true, "region": "us-east-1", "accountId": ACCOUNT,
                       "role": "ReadOnly", "sourceProfile": null, "keys": false})
            })
            .collect();
        json!({"connections": connections, "profiles": profiles, "signIn": self.sign_in})
    }

    fn find(&mut self, id: &str) -> Option<&mut Value> {
        self.connections.iter_mut().find(|c| c["id"] == id)
    }

    /// Adds a connection as `integrations.aws.save` keeps it; its id.
    fn add(&mut self, name: &str, fields: Value) -> String {
        let id = name
            .to_lowercase()
            .split(|c: char| !c.is_ascii_alphanumeric())
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join("-");
        let mut connection = json!({
            "id": id, "name": name, "type": "default", "profile": null, "region": null,
            "roleArn": null, "externalId": null, "source": null, "keysSet": false,
            "accountId": null, "arn": null, "verifiedAt": null, "error": null,
        });
        if let (Some(c), Some(f)) = (connection.as_object_mut(), fields.as_object()) {
            for (k, v) in f {
                c.insert(k.clone(), v.clone());
            }
        }
        self.connections.push(connection);
        id
    }

    /// Who `id` signs in as, kept on it either way, as HalC2.Aws.verify/1.
    fn verify(&mut self, id: &str) -> Result<Value, String> {
        let keys = self.keys.contains_key(id);
        let signed_in = self.signed_in.clone();
        let Some(connection) = self.find(id) else {
            return Err(format!("{id} is not an AWS connection on this MC."));
        };
        let name = text(&connection["name"]);
        let result = match text(&connection["type"]).as_str() {
            "keys" if !keys => Err(format!("{name} has no access key: add one.")),
            "profile" if !signed_in.contains(&text(&connection["profile"])) => {
                Err(format!("{name}'s SSO session has expired: sign in again."))
            }
            "assumeRole" => Ok(format!(
                "arn:aws:sts::{ACCOUNT}:assumed-role/billing/hal-c2"
            )),
            _ => Ok(format!("arn:aws:iam::{ACCOUNT}:user/{id}")),
        };
        match &result {
            Ok(arn) => {
                connection["accountId"] = json!(ACCOUNT);
                connection["arn"] = json!(arn);
                connection["verifiedAt"] = json!("2026-12-01T12:00:00Z");
                connection["error"] = Value::Null;
            }
            Err(why) => connection["error"] = json!(why),
        }
        result.map(|arn| json!({"accountId": ACCOUNT, "arn": arn}))
    }
}

fn broadcast(mc: &mut FakeMc) {
    let status = mc.part::<FakeAws>().status();
    for id in mc.subscribers("aws") {
        mc.send(&json!({"t": "aws", "id": id, "status": status}));
    }
}

fn forget_identity(connection: &mut Value) {
    for field in ["accountId", "arn", "verifiedAt", "error"] {
        connection[field] = Value::Null;
    }
}

fn answer(mc: &mut FakeMc, rpc: &Rpc) -> Result<Value, String> {
    let id = text(&rpc.payload["id"]);
    let aws = mc.part::<FakeAws>();
    match rpc.method.trim_start_matches("integrations.aws.") {
        "status" => Ok(aws.status()),
        "save" => {
            let given = &rpc.payload["connection"];
            let name = text(&given["name"]);
            if name.trim().is_empty() {
                return Err("Give the connection a name.".into());
            }
            let mut fields = given.clone();
            if let Some(f) = fields.as_object_mut() {
                f.remove("id");
                f.remove("name");
            }
            let id = aws.add(&name, fields);
            Ok(json!({"id": id, "status": aws.status()}))
        }
        "remove" => {
            let users: Vec<String> = aws
                .connections
                .iter()
                .filter(|c| c["type"] == "assumeRole" && c["source"] == id.as_str())
                .map(|c| text(&c["name"]))
                .collect();
            if !users.is_empty() {
                return Err(format!(
                    "{} takes on its role with {id}; change that first.",
                    users.join(", ")
                ));
            }
            aws.keys.remove(&id);
            aws.connections.retain(|c| c["id"] != id.as_str());
            Ok(aws.status())
        }
        "saveKeys" => {
            let key = text(&rpc.payload["accessKeyId"]);
            let secret = text(&rpc.payload["secretAccessKey"]);
            if !key.starts_with("AKIA") || secret.is_empty() {
                return Err("That is not an AWS access key ID and secret.".into());
            }
            let Some(connection) = aws.find(&id) else {
                return Err(format!("{id} is not an AWS connection on this MC."));
            };
            forget_identity(connection);
            aws.keys.insert(id, (key, secret));
            Ok(aws.status())
        }
        "forgetKeys" => {
            aws.keys.remove(&id);
            if let Some(connection) = aws.find(&id) {
                forget_identity(connection);
            }
            Ok(aws.status())
        }
        "verify" => aws.verify(&id),
        "signIn" => {
            let profiles = aws.profiles.clone();
            let profile = aws
                .find(&id)
                .filter(|c| c["type"] == "profile")
                .map(|c| text(&c["profile"]))
                .filter(|p| profiles.contains(p));
            let Some(profile) = profile else {
                return Err(format!(
                    "{id} does not sign in with an SSO profile in this MC's AWS config."
                ));
            };
            // The CLI prints its device code after the call is answered.
            let starting = json!({"connection": id, "profile": profile, "status": "starting",
                                  "url": null, "code": null, "error": null});
            let mut waiting = starting.clone();
            waiting["status"] = json!("waiting");
            waiting["url"] = json!(DEVICE_URL);
            waiting["code"] = json!(DEVICE_CODE);
            aws.sign_in = Some(waiting);
            Ok(starting)
        }
        other => Err(format!("unknown method integrations.aws.{other}")),
    }
}

fn serve_aws(mc: &mut FakeMc) {
    mc.on_shape("aws", |mc, id, _| {
        let status = mc.part::<FakeAws>().status();
        mc.send(&json!({"t": "aws", "id": id, "status": status}));
        Ok(())
    });
    for method in [
        "status",
        "save",
        "remove",
        "saveKeys",
        "forgetKeys",
        "verify",
        "signIn",
    ] {
        mc.on_rpc(&format!("integrations.aws.{method}"), |mc, rpc| {
            match answer(mc, rpc) {
                Ok(result) => mc.reply(rpc, result),
                Err(why) => mc.refuse(rpc, &why),
            }
            broadcast(mc);
            Ok(())
        });
    }
}

fn section(world: &World) -> Value {
    world.state("awsSettings")
}

fn named(world: &World, name: &str) -> Value {
    section(world)["connections"]
        .as_array()
        .and_then(|cs| cs.iter().find(|c| c["name"] == name).cloned())
        .unwrap_or(Value::Null)
}

/// Opens Integrations once the Givens have set the MC up and waits for the
/// AWS section to take a change: loaded, editable and idle.
fn idle(world: &mut World) -> Outcome {
    open_integrations(world)?;
    world.wait_for_with(
        |w| {
            let aws = section(w);
            aws["open"] == true && aws["editable"] == true && text(&aws["pending"]).is_empty()
        },
        |w| {
            format!(
                "the AWS section to be ready for a change; it is {}",
                show(&section(w))
            )
        },
    )
}

fn act(world: &mut World, action: &str, payload: Value) -> Outcome {
    idle(world)?;
    world.dispatch(&format!("awsSettings.{action}"), payload)
}

/// The id of the connection named `name`, once it is listed.
fn id_of(world: &mut World, name: &str) -> Result<String, crate::harness::Failure> {
    idle(world)?;
    world.wait_for_with(
        |w| !named(w, name).is_null(),
        |w| format!("{name} to be listed; the section is {}", show(&section(w))),
    )?;
    Ok(text(&named(world, name)["id"]))
}

fn add(world: &mut World, payload: Value) -> Outcome {
    let name = text(&payload["connection"]["name"]);
    act(world, "save", payload)?;
    world.wait_for_with(
        |w| !named(w, &name).is_null() && text(&section(w)["pending"]).is_empty(),
        |w| format!("{name} to be added; the section is {}", show(&section(w))),
    )
}

pub fn register(steps: &mut Steps) {
    steps.extension(serve_aws);

    steps.step(
        &format!("the AWS config has the SSO profile {Q}"),
        |world, c, _| {
            world.mc.part::<FakeAws>().profiles.push(c[0].clone());
            broadcast(&mut world.mc);
            Ok(())
        },
    );
    steps.step(
        &format!("the AWS connection {Q} with the MC's own credentials"),
        |world, c, _| {
            world
                .mc
                .part::<FakeAws>()
                .add(&c[0], json!({"type": "default"}));
            broadcast(&mut world.mc);
            Ok(())
        },
    );
    steps.step(
        &format!("the AWS connection {Q} with an access key"),
        |world, c, _| {
            let aws = world.mc.part::<FakeAws>();
            let id = aws.add(&c[0], json!({"type": "keys"}));
            aws.keys.insert(id, (ACCESS_KEY_ID.into(), SECRET.into()));
            broadcast(&mut world.mc);
            Ok(())
        },
    );

    steps.step(
        &format!("the user adds the AWS connection {Q} with an access key"),
        |world, c, _| {
            let name = c[0].clone();
            add(
                world,
                json!({"connection": {"name": name, "type": "keys"},
                       "accessKeyId": ACCESS_KEY_ID, "secretAccessKey": SECRET}),
            )?;
            world.wait_for_with(
                |w| named(w, &name)["keysSet"] == true,
                |w| format!("its key to be saved; the section is {}", show(&section(w))),
            )
        },
    );
    steps.step(
        &format!("the user adds the AWS connection {Q} with the profile {Q}"),
        |world, c, _| {
            add(
                world,
                json!({"connection": {"name": c[0], "type": "profile", "profile": c[1]}}),
            )
        },
    );
    steps.step(
        &format!("the user adds the AWS connection {Q} taking on a role with {Q}"),
        |world, c, _| {
            let source = id_of(world, &c[1])?;
            add(
                world,
                json!({"connection": {
                    "name": c[0], "type": "assumeRole", "source": source,
                    "roleArn": format!("arn:aws:iam::{ACCOUNT}:role/billing"),
                }}),
            )
        },
    );

    steps.step(
        &format!("the user checks the AWS connection {Q}"),
        |world, c, _| {
            let id = id_of(world, &c[0])?;
            act(world, "verify", json!({"id": id}))
        },
    );
    steps.step(
        &format!("the AWS connection {Q} shows the account {Q} and its ARN"),
        |world, c, _| {
            let (name, account) = (c[0].clone(), c[1].clone());
            world.wait_for_with(
                |w| {
                    let connection = named(w, &name);
                    connection["accountId"] == account.as_str()
                        && text(&connection["arn"]).starts_with("arn:aws:")
                        && connection["error"].is_null()
                },
                |w| {
                    format!(
                        "{name} to show the account {account}; the section is {}",
                        show(&section(w))
                    )
                },
            )
        },
    );
    steps.step(
        "its access key shows as set but is never shown again",
        |world, _, _| {
            let held = world
                .mc
                .part::<FakeAws>()
                .keys
                .values()
                .any(|(key, secret)| key == ACCESS_KEY_ID && secret == SECRET);
            expect!(held, "the MC's secret store to hold the access key");
            let shown = show(&section(world));
            expect!(
                shown.contains("\"keysSet\":true")
                    && !shown.contains(ACCESS_KEY_ID)
                    && !shown.contains(SECRET),
                "the key to show only as set; the section is {shown}"
            );
            Ok(())
        },
    );

    steps.step(
        &format!("the user signs in to the AWS connection {Q}"),
        |world, c, _| {
            let id = id_of(world, &c[0])?;
            act(world, "signIn", json!({"id": id}))
        },
    );
    steps.step(
        "the page shows the device code and where to confirm it",
        |world, _, _| {
            world.set_clipboard("");
            world.wait_for_with(
                |w| {
                    let sign_in = &section(w)["signIn"];
                    sign_in["status"] == "waiting"
                        && sign_in["code"] == DEVICE_CODE
                        && sign_in["url"] == DEVICE_URL
                },
                |w| {
                    format!(
                        "the device code to show; the section is {}",
                        show(&section(w))
                    )
                },
            )?;
            world.dispatch("awsSettings.copyCode", json!({}))?;
            world.wait_for_with(
                |w| w.clipboard() == DEVICE_CODE,
                |w| {
                    format!(
                        "the code to be copied; the clipboard holds {}",
                        w.clipboard()
                    )
                },
            )
        },
    );
    // Confirming happens in the browser; the MC hears the CLI finish, ends
    // the sign-in and checks who it is.
    steps.step("the user confirms the code", |world, _, _| {
        let aws = world.mc.part::<FakeAws>();
        let Some(sign_in) = aws.sign_in.take() else {
            return Err(crate::harness::Failure(
                "no sign-in was waiting for its code".into(),
            ));
        };
        aws.signed_in.push(text(&sign_in["profile"]));
        let _ = aws.verify(&text(&sign_in["connection"]));
        broadcast(&mut world.mc);
        Ok(())
    });

    steps.step(
        &format!("the AWS connection {Q} cannot be removed while {Q} uses it"),
        |world, c, _| {
            let (name, user) = (c[0].clone(), c[1].clone());
            let id = id_of(world, &name)?;
            world.wait_for_with(
                |w| named(w, &name)["usedBy"] == json!([user.as_str()]),
                |w| {
                    format!(
                        "{name} to show it is used by {user}; the section is {}",
                        show(&section(w))
                    )
                },
            )?;
            act(world, "remove", json!({"id": id}))?;
            world.wait_for_with(
                |w| {
                    let aws = section(w);
                    text(&aws["pending"]).is_empty() && text(&aws["error"]).contains(&user)
                },
                |w| {
                    format!(
                        "the removal to be refused; the section is {}",
                        show(&section(w))
                    )
                },
            )?;
            let kept = world
                .mc
                .part::<FakeAws>()
                .connections
                .iter()
                .any(|c| c["name"] == name.as_str());
            expect!(
                kept && !named(world, &name).is_null(),
                "{name} to stay; the section is {}",
                show(&section(world))
            );
            Ok(())
        },
    );

    steps.step(
        &format!("the user forgets the access key of {Q}"),
        |world, c, _| {
            let id = id_of(world, &c[0])?;
            act(world, "forgetKeys", json!({"id": id}))
        },
    );
    steps.step(
        &format!("the access key of {Q} shows as not set"),
        |world, c, _| {
            let name = c[0].clone();
            world.wait_for_with(
                |w| named(w, &name)["keysSet"] == false && text(&section(w)["pending"]).is_empty(),
                |w| {
                    format!(
                        "{name}'s key to show as not set; the section is {}",
                        show(&section(w))
                    )
                },
            )
        },
    );
    steps.step("the secret store no longer holds it", |world, _, _| {
        let held = !world.mc.part::<FakeAws>().keys.is_empty();
        expect!(!held, "the MC's secret store to hold no access key");
        Ok(())
    });
}
