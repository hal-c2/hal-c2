//! What mobile-qt's tst_Pairing checked of pairing, over the whole phone
//! (tests/phone) and the MCs its links name, as scripted exchanges: the
//! form the user fills, what each answer says, what the device keeps, and
//! the way a second environment sits beside the first.
//!
//! The slots that need a real MC to answer after pairing (its socket, a
//! ticket, its threads, the connection's own phase) or the desktop's
//! `connection.pair` have no seam here; tests/phone/mod.rs says why, and
//! the report that came with this file lists them.

mod phone;

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use hal_c2_mc::pairing::{Link, Outcome, Pairing as Exchanged, read_link};
use hal_c2_mobile::pairing::Exchange;
use hal_c2_shell::bridge::Bridge;
use phone::{DEAD, Home, How, LABELS, NAMES, ORIGINS, Phone, World, session_of};
use serde_json::{Value, json};

const NOT_SAVED: &str = "This environment could not be paired: its session could not be saved on this device. The link is used now, so ask the environment for a fresh one.";
const NOT_A_LINK: &str =
    "That is not a pairing link. Enter the link the environment gave you, with its token.";
const OUTSIDE: &str = "The link that opened HAL-C2 is not a pairing link. Nothing was changed.";

fn unpaired() -> Value {
    json!({"phase": "unpaired", "adding": false, "offered": "", "error": "", "link": "", "origin": "", "label": ""})
}

fn paired(mc: usize) -> Value {
    json!({"phase": "paired", "adding": false, "offered": "", "error": "", "link": "",
        "origin": ORIGINS[mc], "label": LABELS[mc]})
}

/// A phone, over an MC `world` that answers at once, and a link on `mc`
/// that has not been spent.
struct Rig {
    home: Home,
    world: World,
    phone: Phone,
    links: usize,
}

impl Rig {
    fn new(name: &str) -> Rig {
        let home = Home::new();
        let world = World::new();
        let phone = Phone::start(name, &home, world.exchange());
        Rig {
            home,
            world,
            phone,
            links: 0,
        }
    }

    /// The text of a link `mc` gave out, once.
    fn link(&mut self, mc: usize) -> String {
        self.links += 1;
        let token = format!("pair-{}-{}", NAMES[mc], self.links);
        self.world.issue(mc, &token);
        format!("{}/?token={token}", ORIGINS[mc])
    }

    /// The phone as the next start finds it.
    fn restart(&mut self, name: &str) {
        self.world.drop_all();
        self.phone.finish();
        self.phone = Phone::start(name, &self.home, self.world.exchange());
    }

    /// The user enters `link` and the phone answers.
    fn pair(&mut self, link: &str) {
        self.phone.say("pairing.pair", "link", link);
        assert!(
            self.phone.until(|p| p.phase() != "pairing"),
            "no answer to {link}"
        );
    }

    fn pair_on(&mut self, mc: usize) {
        let link = self.link(mc);
        self.pair(&link);
    }

    fn kept(&self) -> Option<Value> {
        let text = std::fs::read_to_string(self.home.pairing()).ok()?;
        serde_json::from_str(&text).ok()
    }

    fn beside(&self) -> Vec<String> {
        self.phone
            .saved()
            .into_iter()
            .map(|saved| saved.0)
            .collect()
    }
}

fn toasts(phone: &Phone) -> Vec<Value> {
    Bridge::of(&phone.engine)
        .published(&phone.engine, "toasts")
        .and_then(|toasts| toasts.get("items").and_then(Value::as_array).cloned())
        .unwrap_or_default()
}

/// An exchange that answers every link with `outcome` at `origin`.
fn answering(outcome: Outcome, descriptor: Value) -> Exchange {
    Arc::new(move |link: &Link, _| Exchanged {
        outcome,
        origin: link.origins.first().cloned().unwrap_or_default(),
        token: String::new(),
        descriptor: descriptor.as_object().cloned().unwrap_or_default(),
        expires_at: None,
    })
}

// First launch with no environments invites the user to add one.
#[test]
fn first_launch_has_nothing_paired() {
    let rig = Rig::new("first-launch");
    assert_eq!(rig.phone.state(), unpaired());
    assert_eq!(rig.phone.open_for(), "");
    assert!(rig.beside().is_empty());
    assert!(!rig.home.pairing().exists());
}

// Pasting a pairing link adds the environment, and the session it buys is
// kept for the device's user alone. (The form the MC is told, with who
// asked, is apps/desktop/mc/tests/pairing.rs.)
#[test]
fn a_pairing_link_adds_the_environment() {
    use std::os::unix::fs::PermissionsExt;
    let mut rig = Rig::new("pair-adds");
    let link = rig.link(0);
    rig.phone.say("pairing.pair", "link", &link);
    assert_eq!(rig.phone.phase(), "pairing", "the answer is not yet in");
    assert!(rig.phone.until(|p| p.phase() == "paired"));
    assert_eq!(rig.phone.state(), paired(0));
    assert_eq!(rig.world.sold(0), 1);
    assert_eq!(rig.phone.open_for(), "env-a");
    assert_eq!(
        rig.kept(),
        Some(json!({"origin": ORIGINS[0], "token": session_of(0, 1),
            "label": LABELS[0], "environmentId": "env-a"}))
    );
    let mode = std::fs::metadata(rig.home.pairing())
        .expect("kept")
        .permissions()
        .mode();
    assert_eq!(mode & 0o777, 0o600);
}

// The address the user types is completed with a sensible scheme.
#[test]
fn an_address_is_completed_with_a_scheme() {
    let rows: [(&str, &[&str], &str); 11] = [
        (
            "192.168.1.20:3773#token=abc",
            &["https://192.168.1.20:3773", "http://192.168.1.20:3773"],
            "abc",
        ),
        (
            "devbox.tailnet.ts.net#token=abc",
            &[
                "https://devbox.tailnet.ts.net",
                "http://devbox.tailnet.ts.net",
            ],
            "abc",
        ),
        (
            "https://devbox.example/?token=a",
            &["https://devbox.example"],
            "a",
        ),
        (
            "http://192.168.1.20:3780/?token=a",
            &["http://192.168.1.20:3780"],
            "a",
        ),
        (
            "https://box.tailnet.ts.net/pair#token=a",
            &["https://box.tailnet.ts.net"],
            "a",
        ),
        (
            "https://devbox.example/?token=query#token=fragment",
            &["https://devbox.example"],
            "fragment",
        ),
        (
            "  devbox.example:3780/?token=a%2Fb \n",
            &["https://devbox.example:3780", "http://devbox.example:3780"],
            "a/b",
        ),
        ("https://devbox.example/", &[], ""),
        ("#token=abc", &[], ""),
        ("ssh://devbox.example/?token=a", &[], ""),
        ("", &[], ""),
    ];
    for (typed, tried, token) in rows {
        let link = read_link(typed);
        assert_eq!(link.is_some(), !tried.is_empty(), "{typed:?}");
        let Some(link) = link else { continue };
        assert_eq!(link.origins, tried, "{typed:?}");
        assert_eq!(link.token, token, "{typed:?}");
    }
}

// An address typed without a scheme hands the exchange both HTTPS and plain
// HTTP, and the phone is paired at the origin the exchange says answered.
// The exchange trying each in turn is `an_origin_that_does_not_answer_passes_to_the_next`
// in apps/desktop/mc/tests/pairing.rs, against a fake MC over sockets.
#[test]
fn an_address_without_a_scheme_tries_https_then_http() {
    let home = Home::new();
    let tried = Arc::new(AtomicUsize::new(0));
    let seen = tried.clone();
    let exchange: Exchange = Arc::new(move |link: &Link, _| {
        seen.store(link.origins.len(), Ordering::SeqCst);
        // Only plain HTTP answers: the way the exchange tries each in turn.
        let http = link.origins.last().cloned().unwrap_or_default();
        let mut descriptor = serde_json::Map::new();
        descriptor.insert("environmentId".into(), "env-a".into());
        descriptor.insert("label".into(), "devbox".into());
        Exchanged {
            outcome: Outcome::Paired,
            origin: http,
            token: "session".into(),
            descriptor,
            expires_at: None,
        }
    });
    let mut phone = Phone::start("no-scheme", &home, exchange);
    phone.say("pairing.pair", "link", "192.168.1.20:3780#token=abc");
    assert!(phone.until(|p| p.phase() != "pairing"));
    assert_eq!(phone.text("error"), "");
    assert_eq!(phone.phase(), "paired");
    assert_eq!(phone.text("origin"), "http://192.168.1.20:3780");
    assert_eq!(tried.load(Ordering::SeqCst), 2);
}

// A spent or wrong pairing token is refused, and the form keeps the link.
#[test]
fn a_refused_token_keeps_the_form() {
    let refused = |link: &str| {
        json!({"phase": "unpaired", "adding": false, "offered": "",
            "error": "Pairing failed: the link was already used or has expired. Ask the environment for a fresh one.",
            "link": link, "origin": "", "label": ""})
    };
    // Wrong.
    let mut rig = Rig::new("wrong-token");
    let link = format!("{}/?token=never-issued", ORIGINS[0]);
    rig.pair(&link);
    assert_eq!(rig.phone.state(), refused(&link));
    assert_eq!(rig.world.sold(0), 0);
    assert_eq!(rig.phone.open_for(), "");
    assert!(!rig.home.pairing().exists());

    // Spent, by another phone.
    let link = rig.link(0);
    let mut first = Phone::start("spent-first", &Home::new(), rig.world.exchange());
    first.say("pairing.pair", "link", &link);
    assert!(first.until(|p| p.phase() == "paired"));
    assert_eq!(rig.world.sold(0), 1);
    rig.pair(&link);
    assert_eq!(rig.phone.state(), refused(&link));
    assert_eq!(rig.world.sold(0), 1, "the link bought nothing twice");
    assert_eq!(rig.phone.open_for(), "");
    assert!(!rig.home.pairing().exists());
}

// An unreachable address reports that the environment cannot be reached.
#[test]
fn an_unreachable_address_says_so() {
    for scheme in ["http://", ""] {
        let mut rig = Rig::new("unreachable");
        let address = DEAD.trim_start_matches("http://");
        let link = format!("{scheme}{address}/?token=abc");
        rig.pair(&link);
        assert_eq!(
            rig.phone.text("error"),
            format!(
                "The environment at {address} could not be reached. Check the address, and that this device is on its network."
            )
        );
        assert_eq!(rig.phone.phase(), "unpaired");
        assert_eq!(rig.phone.text("link"), link);
        assert_eq!(rig.phone.open_for(), "");
        assert!(!rig.home.pairing().exists());
    }
}

// The machine answers HTTPS, with a certificate the phone does not trust.
#[test]
fn an_untrusted_certificate_says_so() {
    let home = Home::new();
    let mut phone = Phone::start("untrusted", &home, answering(Outcome::Untrusted, json!({})));
    let link = "router.lan:80/?token=abc";
    phone.say("pairing.pair", "link", link);
    assert!(phone.until(|p| p.phase() != "pairing"));
    assert_eq!(
        phone.text("error"),
        "The certificate at router.lan:80 is not trusted on this device, so pairing stopped. To pair without encryption, write the address out as http://router.lan:80."
    );
    assert_eq!(phone.phase(), "unpaired");
    assert_eq!(phone.text("link"), link);
    assert!(!home.pairing().exists());
}

// Something answers at the address, and it is not an MC.
#[test]
fn an_address_that_is_not_an_mc_says_so() {
    let home = Home::new();
    let mut phone = Phone::start("not-mc", &home, answering(Outcome::NotMc, json!({})));
    let link = "http://router.lan:80/?token=abc";
    phone.say("pairing.pair", "link", link);
    assert!(phone.until(|p| p.phase() != "pairing"));
    assert_eq!(
        phone.text("error"),
        "router.lan answered, but it is not a HAL-C2 environment. Check the address."
    );
    assert_eq!(phone.phase(), "unpaired");
    assert_eq!(phone.text("link"), link);
    assert!(!home.pairing().exists());
}

// What is entered is not a pairing link at all.
#[test]
fn text_that_is_not_a_link_says_so() {
    let mut rig = Rig::new("not-a-link");
    rig.phone.say("pairing.pair", "link", "devbox.example");
    assert_eq!(rig.phone.phase(), "unpaired");
    assert_eq!(rig.phone.text("error"), NOT_A_LINK);
    assert_eq!(rig.phone.text("link"), "devbox.example");
    assert!(rig.world.asked().is_empty(), "nothing was spent");
}

// An environment running an incompatible version is explained.
#[test]
fn an_incompatible_version_is_explained() {
    let rows = [
        (
            hal_c2_mc::PROTOCOL + 1,
            "This app is too old for My MacBook. Update the app: the two need compatible versions of HAL-C2.",
        ),
        (
            hal_c2_mc::PROTOCOL - 1,
            "My MacBook runs an older HAL-C2 than this app. Update it: the two need compatible versions of HAL-C2.",
        ),
    ];
    for (protocol, told) in rows {
        let home = Home::new();
        let descriptor = json!({"label": "My MacBook", "orchestrationProtocolVersion": protocol});
        let mut phone = Phone::start(
            "incompatible",
            &home,
            answering(Outcome::Incompatible, descriptor),
        );
        phone.say(
            "pairing.pair",
            "link",
            &format!("{}/?token=abc", ORIGINS[0]),
        );
        assert!(phone.until(|p| p.phase() != "pairing"));
        assert_eq!(phone.text("error"), told);
        assert_eq!(phone.phase(), "unpaired");
        assert_eq!(phone.open_for(), "", "it is not synced");
        assert!(!home.pairing().exists());
    }
}

// Pairing with an environment that is already paired updates it instead of
// duplicating it, at the same address and at another address of it.
#[test]
fn pairing_again_does_not_duplicate() {
    for elsewhere in [false, true] {
        let home = Home::new();
        let sold = Arc::new(AtomicUsize::new(0));
        let count = sold.clone();
        let exchange: Exchange = Arc::new(move |link: &Link, _| {
            let n = count.fetch_add(1, Ordering::SeqCst) + 1;
            let mut descriptor = serde_json::Map::new();
            descriptor.insert("environmentId".into(), "env-a".into());
            descriptor.insert("label".into(), "My MacBook".into());
            Exchanged {
                outcome: Outcome::Paired,
                origin: link.origins.first().cloned().unwrap_or_default(),
                token: format!("session-{n}"),
                descriptor,
                expires_at: None,
            }
        });
        let mut phone = Phone::start("again", &home, exchange);
        phone.say(
            "pairing.pair",
            "link",
            &format!("{}/?token=one", ORIGINS[0]),
        );
        assert!(phone.until(|p| p.phase() == "paired"));
        let again = if elsewhere { ORIGINS[1] } else { ORIGINS[0] };
        phone.say("pairing.pair", "link", &format!("{again}/?token=two"));
        assert!(phone.until(|p| p.phase() == "paired" && p.text("origin") == again));
        assert_eq!(phone.text("error"), "");
        assert_eq!(phone.open_for(), "env-a");
        assert!(phone.saved().is_empty(), "one environment, once");
        let kept: Value =
            serde_json::from_str(&std::fs::read_to_string(home.pairing()).expect("kept"))
                .expect("json");
        assert_eq!(
            kept,
            json!({"origin": again, "token": "session-2",
                "label": "My MacBook", "environmentId": "env-a"})
        );
    }
}

// Pairing with another adds it beside the one the phone had; forgetting it
// leaves the first, and forgetting the first puts it in the first one's
// place, across restarts.
#[test]
fn pairing_with_another_adds_it_beside() {
    let mut rig = Rig::new("beside");
    rig.pair_on(0);
    rig.phone.dispatch("pairing.add", Value::Null);
    rig.pair_on(1);
    assert_eq!(rig.phone.text("error"), "");
    assert!(!rig.phone.flag("adding"));
    assert_eq!(rig.phone.text("label"), LABELS[0]);
    assert_eq!(rig.kept().expect("kept")["environmentId"], "env-a");
    assert_eq!(rig.beside(), ["env-b"]);
    assert_eq!(rig.phone.open_for(), "env-a", "the first stays the shell's");

    // Forgetting the second leaves the first.
    rig.phone.say("pairing.forget", "id", "env-b");
    assert!(rig.beside().is_empty());
    assert_eq!(rig.phone.text("label"), LABELS[0]);
    assert_eq!(rig.phone.open_for(), "env-a");

    // Paired again, it is there after a restart too.
    rig.phone.dispatch("pairing.add", Value::Null);
    rig.pair_on(1);
    assert_eq!(rig.beside(), ["env-b"]);
    rig.restart("beside-again");
    assert_eq!(rig.beside(), ["env-b"]);
    assert_eq!(rig.phone.open_for(), "env-a");

    // Forgetting the first puts the second in its place.
    rig.phone.dispatch("pairing.forget", Value::Null);
    rig.phone.settle(0);
    assert_eq!(rig.phone.phase(), "paired");
    assert_eq!(rig.phone.text("label"), LABELS[1]);
    let kept = rig.kept().expect("kept");
    assert_eq!(kept["environmentId"], "env-b");
    assert_eq!(kept["token"], session_of(1, 2));
    assert!(rig.beside().is_empty());
    assert_eq!(rig.phone.open_for(), "env-b");
    rig.restart("beside-promoted");
    assert_eq!(rig.phone.text("label"), LABELS[1]);
    assert!(rig.beside().is_empty());
    assert_eq!(rig.phone.open_for(), "env-b");
}

fn app_link(link: &str) -> String {
    let encoded: String = url::form_urlencoded::byte_serialize(link.as_bytes()).collect();
    format!("hal-c2://pair?pairingUrl={encoded}")
}

// A link from outside the app leaves the paired environment as it was,
// shows the address it names, and is spent only when the user pairs.
#[test]
fn a_link_from_outside_leaves_the_paired_environment() {
    let mut rig = Rig::new("outside");
    rig.pair_on(0);
    let kept = rig.kept();
    let before = rig.phone.state();

    let link = rig.link(1);
    rig.phone.offer(&app_link(&link));
    let mut offered = before.clone();
    offered["adding"] = true.into();
    offered["link"] = link.clone().into();
    offered["offered"] = ORIGINS[1].into();
    assert_eq!(rig.phone.state(), offered);
    assert_eq!(rig.world.asked().len(), 1, "it was not spent");
    assert_eq!(rig.kept(), kept);
    assert_eq!(rig.phone.open_for(), "env-a");

    // Back: as it was.
    rig.phone.dispatch("pairing.cancel", Value::Null);
    assert_eq!(rig.phone.state(), before);
    assert_eq!(rig.kept(), kept);
    assert_eq!(rig.world.asked().len(), 1);

    // And the same link, once the user pairs with it, adds it beside.
    rig.phone.offer(&app_link(&link));
    assert!(rig.phone.flag("adding"));
    rig.pair(&link);
    assert_eq!(rig.phone.text("label"), LABELS[0]);
    assert!(!rig.phone.flag("adding"));
    assert_eq!(rig.phone.text("offered"), "");
    assert_eq!(rig.kept().expect("kept")["environmentId"], "env-a");
    assert_eq!(rig.beside(), ["env-b"]);
}

// The address said belongs to the link that was handed over, not to what
// the user then writes over it.
#[test]
fn the_offered_address_goes_with_its_link() {
    let mut rig = Rig::new("offered");
    rig.phone
        .offer("hal-c2://pair?pairingUrl=https%3A%2F%2Fdevbox.example%2Fpair%23token%3Dabc");
    assert!(!rig.phone.text("offered").is_empty());
    rig.pair(&format!("{DEAD}/?token=abc"));
    assert_eq!(rig.phone.text("offered"), "");
    assert!(rig.phone.text("error").contains("could not be reached"));
}

// A link from outside the app that is not a pairing link changes nothing.
#[test]
fn a_link_that_is_not_a_pairing_link_changes_nothing() {
    let rows = [
        "hal-c2://pair",
        "hal-c2://pair?pairingUrl=javascript%3Aalert(1)%2F%2F%23token%3Dabc",
        "hal-c2://pair?pairingUrl=hal-c2%3A%2F%2Fpair%3FpairingUrl%3Dhttps%253A%252F%252Fdevbox.example%252Fpair%2523token%253Dabc",
        "hal-c2://thread/env-a/t-1",
    ];
    for link in rows {
        let mut rig = Rig::new("not-pairing-link");
        // With no environment, the pairing screen says so and keeps what
        // was entered.
        let typed = format!("{DEAD}/?token=abc");
        rig.pair(&typed);
        rig.phone.offer(link);
        let mut refused = unpaired();
        refused["error"] = OUTSIDE.into();
        refused["link"] = typed.into();
        assert_eq!(rig.phone.state(), refused, "{link}");
        assert!(!rig.home.pairing().exists());

        // With one, a notice says so over whatever the user is looking at.
        rig.pair_on(0);
        let state = rig.phone.state();
        let kept = rig.kept();
        rig.phone.offer(link);
        let shown = toasts(&rig.phone);
        let toast = shown.first().unwrap_or_else(|| panic!("no notice: {link}"));
        assert_eq!(toast["title"], "Not a pairing link", "{link}");
        assert_eq!(toast["description"], OUTSIDE, "{link}");
        assert_eq!(rig.phone.state(), state, "{link}");
        assert_eq!(rig.kept(), kept, "{link}");
        assert_eq!(rig.world.sold(0), 1, "{link}");
    }
}

// Settings' way to another environment, and the way back from it.
#[test]
fn adding_shows_the_pairing_screen_and_cancelling_leaves_it() {
    let mut rig = Rig::new("adding");
    // A device with no environment is at the pairing screen already.
    rig.phone.dispatch("pairing.add", Value::Null);
    assert_eq!(rig.phone.state(), unpaired());

    rig.pair_on(0);
    let before = rig.phone.state();
    let kept = rig.kept();
    rig.phone.dispatch("pairing.add", Value::Null);
    let mut adding = before.clone();
    adding["adding"] = true.into();
    assert_eq!(rig.phone.state(), adding);

    // A link that fails leaves the user there, with the environment they had.
    let dead = format!("{DEAD}/?token=abc");
    rig.pair(&dead);
    assert_eq!(rig.phone.phase(), "paired");
    assert!(rig.phone.flag("adding"));
    assert_eq!(rig.phone.text("link"), dead);
    assert!(rig.phone.text("error").contains("could not be reached"));
    assert_eq!(rig.kept(), kept);

    rig.phone.dispatch("pairing.cancel", Value::Null);
    assert_eq!(rig.phone.state(), before);
    assert_eq!(rig.kept(), kept);
    assert_eq!(rig.phone.open_for(), "env-a");

    // There is no way back from a link that is being spent: the session it
    // buys is not left behind on the environment.
    rig.world.how(1, How::Hold);
    rig.phone.dispatch("pairing.add", Value::Null);
    let link = rig.link(1);
    rig.phone.say("pairing.pair", "link", &link);
    assert!(rig.world.wait_held(1, 0));
    assert_eq!(rig.phone.phase(), "pairing");
    rig.phone.dispatch("pairing.cancel", Value::Null);
    assert_eq!(rig.phone.phase(), "pairing");
    rig.world.release(1, 0, false);
    assert!(rig.phone.until(|p| p.phase() == "paired"));
    // Beside the first, which the shell still connects to.
    assert_eq!(rig.phone.text("label"), LABELS[0]);
    assert_eq!(rig.kept(), kept);
    assert_eq!(rig.beside(), ["env-b"]);
}

// Started again, the phone opens the environment it kept without asking.
#[test]
fn a_restart_opens_the_kept_environment() {
    let mut rig = Rig::new("restart");
    rig.pair_on(0);
    rig.restart("restarted");
    // Before anything answers: it is paired, with what it knew of it.
    assert_eq!(rig.phone.state(), paired(0));
    assert_eq!(rig.phone.open_for(), "env-a");
    // On the session it had: nothing was exchanged again.
    assert_eq!(rig.world.asked().len(), 1);
    assert_eq!(rig.world.sold(0), 1);
}

// The user removes the environment from the phone, and it stays removed.
#[test]
fn forgetting_removes_the_environment() {
    let mut rig = Rig::new("forgetting");
    rig.pair_on(0);
    rig.phone.dispatch("pairing.forget", Value::Null);
    assert_eq!(rig.phone.state(), unpaired());
    assert!(!rig.home.pairing().exists());
    assert_eq!(rig.phone.open_for(), "");
    rig.restart("forgotten");
    assert_eq!(rig.phone.state(), unpaired());
    assert_eq!(rig.phone.open_for(), "");
    assert_eq!(rig.world.sold(0), 1, "nothing is paired again");
}

// A session that cannot be deleted from the device is not reported as
// forgotten: it would be opened again at the next start.
#[test]
fn a_session_that_cannot_be_deleted_stays_paired() {
    let mut rig = Rig::new("stuck-delete");
    rig.pair_on(0);
    rig.home.writable(false);
    rig.phone.dispatch("pairing.forget", Value::Null);
    rig.home.writable(true);
    assert_eq!(rig.phone.phase(), "paired");
    assert!(rig.phone.text("error").contains("could not be forgotten"));
    assert!(rig.home.pairing().exists());
    assert_eq!(rig.phone.open_for(), "env-a");

    // Once it can be deleted, forgetting works and the error goes.
    rig.phone.dispatch("pairing.forget", Value::Null);
    assert_eq!(rig.phone.state(), unpaired());
    assert!(!rig.home.pairing().exists());
}

// A forget that fails forgets nothing: a pairing with another environment
// that was under way goes on, and is not told it was cancelled.
#[test]
fn a_forget_that_fails_keeps_a_pairing_in_flight() {
    let mut rig = Rig::new("stuck-in-flight");
    rig.pair_on(0);
    rig.world.how(1, How::Hold);
    rig.phone.dispatch("pairing.add", Value::Null);
    let link = rig.link(1);
    rig.phone.say("pairing.pair", "link", &link);
    assert!(rig.world.wait_held(1, 0));
    assert_eq!(rig.phone.phase(), "pairing");

    rig.home.writable(false);
    rig.phone.dispatch("pairing.forget", Value::Null);
    rig.home.writable(true);
    assert!(rig.phone.text("error").contains("could not be forgotten"));
    assert_eq!(rig.phone.phase(), "pairing");

    // The pairing finishes: the second lands beside the first, which stays
    // the shell's.
    rig.world.release(1, 0, false);
    rig.phone.settle(0);
    assert_eq!(rig.beside(), ["env-b"]);
    assert_eq!(rig.kept().expect("kept")["environmentId"], "env-a");
    assert_eq!(rig.phone.open_for(), "env-a");
}

// A session that cannot be saved on the device is not reported as paired:
// the next start would know nothing of it.
#[test]
fn a_session_that_cannot_be_saved_is_not_paired() {
    let mut rig = Rig::new("unsaved");
    let link = rig.link(0);
    rig.home.writable(false);
    rig.pair(&link);
    rig.home.writable(true);

    // The form says why, with the link still in it.
    let mut unsaved = unpaired();
    unsaved["error"] = NOT_SAVED.into();
    unsaved["link"] = link.into();
    assert_eq!(rig.phone.state(), unsaved);
    assert!(!rig.home.pairing().exists());
    // Nothing was opened with the session the link bought.
    assert_eq!(rig.phone.open_for(), "");
    assert!(rig.beside().is_empty());
    // The link is spent all the same.
    assert_eq!(rig.world.sold(0), 1);

    // Once it can be saved, a fresh link pairs and the error goes.
    rig.pair_on(0);
    assert_eq!(rig.phone.phase(), "paired");
    assert_eq!(rig.phone.text("error"), "");
    assert_eq!(rig.kept().expect("kept")["token"], session_of(0, 2));
    assert_eq!(rig.phone.open_for(), "env-a");
}

// Nor does it take the place of the environment the phone has: that one
// stays as it was, now and at the next start.
#[test]
fn a_session_that_cannot_be_saved_replaces_nothing() {
    for another in [true, false] {
        let mut rig = Rig::new("unsaved-beside");
        rig.pair_on(0);
        rig.phone.dispatch("pairing.add", Value::Null);
        let adding = rig.phone.state();
        let kept = rig.kept();
        let mc = if another { 1 } else { 0 };
        let sold = rig.world.sold(mc);
        let link = rig.link(mc);
        rig.home.writable(false);
        rig.pair(&link);
        rig.home.writable(true);

        // Still at the pairing screen, which says why, with the link in it.
        let mut unsaved = adding.clone();
        unsaved["error"] = NOT_SAVED.into();
        unsaved["link"] = link.into();
        assert_eq!(rig.phone.state(), unsaved, "another: {another}");
        assert_eq!(rig.kept(), kept);
        assert_eq!(rig.phone.open_for(), "env-a");
        assert!(rig.beside().is_empty());
        // The link is spent all the same.
        assert_eq!(rig.world.sold(mc), sold + 1);

        // Back: the environment it had, and the session it had with it.
        rig.phone.dispatch("pairing.cancel", Value::Null);
        let mut back = adding;
        back["adding"] = false.into();
        assert_eq!(rig.phone.state(), back);
        assert_eq!(rig.kept().expect("kept")["token"], session_of(0, 1));
        rig.restart("unsaved-beside-again");
        assert_eq!(rig.phone.text("label"), LABELS[0]);
        assert_eq!(rig.phone.open_for(), "env-a");
    }
}

// Forgetting one environment and pairing with another shows the other alone.
#[test]
fn forget_then_pair_another() {
    let mut rig = Rig::new("forget-then-pair");
    rig.pair_on(0);
    rig.phone.dispatch("pairing.forget", Value::Null);
    rig.pair_on(1);
    assert_eq!(rig.phone.text("error"), "");
    assert_eq!(rig.phone.state(), paired(1));
    assert_eq!(rig.kept().expect("kept")["environmentId"], "env-b");
    assert_eq!(rig.phone.open_for(), "env-b");
    assert!(rig.beside().is_empty());
}
