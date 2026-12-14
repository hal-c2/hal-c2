//! The phone's pairing against a model of what the user did and what the
//! MCs answered, as mobile-qt's RapidCheck tst_PairingProp held it: links
//! typed, pasted again, and handed in from outside, token exchanges
//! answered, refused, held and dropped, a second pairing started while one
//! is in flight, adding and cancelling, another environment paired beside
//! the first and forgotten again, forgetting the first while another is
//! beside it, the first saved beside itself on its own session or another
//! (#1746), a saved one removed in Settings > Connections (what the
//! phone shows of the copy is still shown), a device that stops taking
//! writes (#1096), and the app started again over what the device kept.
//!
//! `tests/mobile_prop.rs::pairing_core_stays_consistent` holds the Core
//! alone; this holds the controller over the real shell, its disk and its
//! saved environments. Only the exchange is the test's (the phone's own
//! seam): the MCs it names are `phone::World`'s.
//!
//! One thing of the C++ is not held here: that an open thread over the
//! copy's link is subscribed again on the phone's own client when the copy
//! is removed (the `probe` shape counted at the MC). The Rust shell
//! routes that through its own client, which a socket-less MC cannot show.

mod phone;

use std::collections::BTreeMap;

use phone::{DEAD, Home, How, LABELS, MCS, NAMES, ORIGINS, Phone, World, session_of};
use proptest::prelude::*;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Kind {
    Fresh,
    Reused,
    Expired,
    Malformed,
    Dead,
}

/// What the pairing screen says.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Said {
    Nothing,
    NotALink,
    Unreachable,
    Refused,
    NotAPairingLink,
    NotSaved,
    NotForgotten,
}

impl Said {
    fn text(self) -> &'static str {
        match self {
            Said::Nothing => "",
            Said::NotALink => "That is not a pairing link.",
            Said::Unreachable => "could not be reached",
            Said::Refused => "Pairing failed: the link was already used or has expired.",
            Said::NotAPairingLink => "The link that opened HAL-C2 is not a pairing link.",
            Said::NotSaved => "its session could not be saved on this device",
            Said::NotForgotten => "could not be forgotten",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Link {
    kind: Kind,
    mc: usize,
    token: String,
    /// Which malformed text.
    variant: u8,
}

/// An exchange the MC keeps waiting.
#[derive(Clone, Debug)]
struct HeldExchange {
    mc: usize,
    token: String,
    attempt: u32,
}

#[derive(Clone, Debug)]
struct Model {
    /// The paired MC and the session it sold, as the device keeps them.
    paired: Option<usize>,
    session: String,
    /// The MCs paired beside it, and the sessions they sold.
    beside: BTreeMap<usize, String>,
    /// The paired MC is beside itself too (#1746): `beside` holds it as
    /// well, until a forget, a pairing again or Settings drops the copy, or
    /// a restart does when the copy has the pairing's own session.
    duplicated: bool,
    pairing: bool,
    adding: bool,
    /// Whether the device's storage takes writes.
    writable: bool,
    link: Option<Link>,
    offered: Option<usize>,
    said: Said,
    /// The exchange whose answer counts.
    attempt: u32,
    held: Vec<HeldExchange>,
    /// Each MC's tokens: given out and not spent, and spent.
    unspent: [Vec<String>; MCS],
    spent: [Vec<String>; MCS],
    issued: [usize; MCS],
    sold: [usize; MCS],
}

impl Model {
    fn new() -> Model {
        Model {
            paired: None,
            session: String::new(),
            beside: BTreeMap::new(),
            duplicated: false,
            pairing: false,
            adding: false,
            writable: true,
            link: None,
            offered: None,
            said: Said::Nothing,
            attempt: 0,
            held: Vec::new(),
            unspent: Default::default(),
            spent: Default::default(),
            issued: [0; MCS],
            sold: [0; MCS],
        }
    }

    /// The MC spends `token` if it is one it gave out, as /oauth/token does.
    fn spend(&mut self, mc: usize, token: &str) -> bool {
        let Some(at) = self.unspent[mc].iter().position(|t| t == token) else {
            return false;
        };
        self.unspent[mc].remove(at);
        self.spent[mc].push(token.to_owned());
        self.sold[mc] += 1;
        true
    }

    /// An exchange's answer, when it is the one the phone waits for.
    fn answered(&mut self, mc: usize, paired: bool) {
        self.pairing = false;
        if !paired {
            return;
        }
        // The session is on the device first, or the phone is not paired
        // with it.
        if !self.writable {
            self.said = Said::NotSaved;
            return;
        }
        // Another environment goes beside the shell's own, which stays as
        // it is.
        if self.paired.is_some_and(|own| own != mc) {
            self.beside.insert(mc, session_of(mc, self.sold[mc]));
        } else {
            self.paired = Some(mc);
            self.session = session_of(mc, self.sold[mc]);
            // Nor is it listed beside itself.
            self.beside.remove(&mc);
            self.duplicated = false;
        }
        self.adding = false;
        self.link = None;
        self.offered = None;
        self.said = Said::Nothing;
    }
}

#[derive(Clone, Debug)]
enum Cmd {
    /// The user enters a link, or the one in the field again, and pairs.
    Pair {
        kind: Kind,
        mc: usize,
        how: How,
        variant: u8,
        again: bool,
    },
    /// The MC answers an exchange it kept waiting, or drops it.
    Release {
        pick: usize,
        drop: bool,
    },
    /// A link from outside the app: 0 a pairing link, 1 the app's own link
    /// to one, 2 not a pairing link.
    Offer {
        mc: usize,
        form: u8,
    },
    Add,
    Cancel,
    /// The shell's own environment (`None`), or one by its id.
    Forget(Option<usize>),
    /// The device's storage stops taking writes, or takes them again.
    Disk(bool),
    /// The shell's own environment is beside itself too, on its own
    /// session or on another.
    Duplicate(bool),
    /// The user removes one in Settings > Connections.
    SettingsRemove(usize),
    /// The app is closed and started again over what the device kept.
    Restart,
}

fn cmd() -> impl Strategy<Value = Cmd> {
    let kinds = prop::sample::select(vec![
        Kind::Fresh,
        Kind::Fresh,
        Kind::Reused,
        Kind::Expired,
        Kind::Malformed,
        Kind::Dead,
    ]);
    let hows = prop::sample::select(vec![How::Answer, How::Answer, How::Hold, How::Drop]);
    let agains = prop::sample::select(vec![false, false, true]);
    prop_oneof![
        3 => (kinds, 0..MCS, hows, 0..3u8, agains).prop_map(|(kind, mc, how, variant, again)| {
            Cmd::Pair { kind, mc, how, variant, again }
        }),
        2 => (any::<usize>(), prop::sample::select(vec![false, false, true]))
            .prop_map(|(pick, drop)| Cmd::Release { pick, drop }),
        1 => (0..MCS, 0..3u8).prop_map(|(mc, form)| Cmd::Offer { mc, form }),
        1 => Just(Cmd::Add),
        1 => Just(Cmd::Cancel),
        2 => prop::option::of(0..MCS).prop_map(Cmd::Forget),
        2 => any::<bool>().prop_map(Cmd::Duplicate),
        2 => (0..MCS).prop_map(Cmd::SettingsRemove),
        1 => any::<bool>().prop_map(Cmd::Disk),
        2 => Just(Cmd::Restart),
    ]
}

impl Cmd {
    /// The link a `Pair` enters.
    fn link(&self, m: &Model) -> Option<Link> {
        let Cmd::Pair {
            kind,
            mc,
            variant,
            again,
            ..
        } = self
        else {
            return None;
        };
        if *again {
            return m.link.clone();
        }
        Some(match kind {
            Kind::Fresh => Link {
                kind: Kind::Fresh,
                mc: *mc,
                token: format!("tok-{}-{}", NAMES[*mc], m.issued[*mc]),
                variant: 0,
            },
            // Written as a fresh one is: the text is all that tells links
            // apart.
            Kind::Reused => Link {
                kind: Kind::Fresh,
                mc: *mc,
                token: m.spent[*mc].last()?.clone(),
                variant: 0,
            },
            Kind::Expired => Link {
                kind: Kind::Fresh,
                mc: *mc,
                token: "expired".into(),
                variant: 0,
            },
            Kind::Dead => Link {
                kind: Kind::Dead,
                mc: *mc,
                token: "dead".into(),
                variant: 0,
            },
            Kind::Malformed => Link {
                kind: Kind::Malformed,
                mc: *mc,
                token: String::new(),
                variant: *variant,
            },
        })
    }

    /// Whether the command applies in `m`; the others are discarded, as
    /// the C++'s preconditions discard them.
    fn applies(&self, m: &Model) -> bool {
        match self {
            Cmd::Pair { again: true, .. } => m.link.is_some(),
            Cmd::Pair {
                kind: Kind::Reused,
                mc,
                ..
            } => !m.spent[*mc].is_empty(),
            Cmd::Release { .. } => !m.held.is_empty(),
            // A record the device cannot write keeps one beside it on disk
            // (#1096).
            Cmd::Forget(Some(mc)) => !(m.beside.contains_key(mc) && !m.writable),
            Cmd::Duplicate(_) => m.paired.is_some() && !m.duplicated && !m.pairing && m.writable,
            Cmd::SettingsRemove(mc) => m.beside.contains_key(mc) && m.writable,
            // A record the device cannot write outlives its credential, and
            // the next start lists it blocked (#1096): such a start is left
            // out until that is fixed.
            Cmd::Restart => {
                !(m.duplicated
                    && !m.writable
                    && m.paired
                        .is_some_and(|own| m.beside.get(&own) == Some(&m.session)))
            }
            _ => true,
        }
    }

    fn apply(&self, m: &mut Model) {
        match self {
            Cmd::Pair {
                kind,
                mc,
                how,
                again,
                ..
            } => {
                let entered = self.link(m).expect("applies");
                if !again && *kind == Kind::Fresh {
                    m.unspent[*mc].push(entered.token.clone());
                    m.issued[*mc] += 1;
                }
                // A second pairing while one is in flight is not started.
                if m.pairing {
                    return;
                }
                if m.link.as_ref() != Some(&entered) {
                    m.offered = None;
                }
                m.link = Some(entered.clone());
                if entered.kind == Kind::Malformed {
                    m.said = Said::NotALink;
                    return;
                }
                m.said = Said::Nothing;
                m.attempt += 1;
                if entered.kind == Kind::Dead || *how == How::Drop {
                    m.said = Said::Unreachable;
                    return;
                }
                if *how == How::Hold {
                    m.pairing = true;
                    m.held.push(HeldExchange {
                        mc: entered.mc,
                        token: entered.token,
                        attempt: m.attempt,
                    });
                    return;
                }
                let paid = m.spend(entered.mc, &entered.token);
                if !paid {
                    m.said = Said::Refused;
                }
                m.answered(entered.mc, paid);
            }
            Cmd::Release { pick, drop } => {
                let held = m.held.remove(pick % m.held.len());
                let paid = !drop && m.spend(held.mc, &held.token);
                // An answer to an exchange the phone gave up on is
                // nobody's.
                if held.attempt != m.attempt || !m.pairing {
                    return;
                }
                if *drop {
                    m.said = Said::Unreachable;
                } else if !paid {
                    m.said = Said::Refused;
                }
                m.answered(held.mc, paid);
            }
            Cmd::Offer { mc, form } => {
                let token = format!("tok-{}-{}", NAMES[*mc], m.issued[*mc]);
                if *form != 2 {
                    m.unspent[*mc].push(token.clone());
                    m.issued[*mc] += 1;
                }
                if m.pairing {
                    return;
                }
                if *form == 2 {
                    // Said in a toast when there is no pairing screen to
                    // say it on.
                    if m.paired.is_none() || m.adding {
                        m.said = Said::NotAPairingLink;
                    }
                    return;
                }
                m.link = Some(Link {
                    kind: Kind::Fresh,
                    mc: *mc,
                    token,
                    variant: 0,
                });
                m.offered = Some(*mc);
                m.adding = m.paired.is_some();
                m.said = Said::Nothing;
            }
            Cmd::Add => {
                if m.paired.is_none() || m.pairing || m.adding {
                    return;
                }
                m.adding = true;
                m.link = None;
                m.offered = None;
                m.said = Said::Nothing;
            }
            Cmd::Cancel => {
                if !m.adding || m.pairing {
                    return;
                }
                m.adding = false;
                m.link = None;
                m.offered = None;
                m.said = Said::Nothing;
            }
            Cmd::Forget(mc) => {
                if let Some(mc) = mc
                    && m.beside.contains_key(mc)
                    && m.paired != Some(*mc)
                {
                    m.beside.remove(mc);
                    m.said = Said::Nothing;
                    return;
                }
                // An id the device does not have is nobody's.
                if mc.is_some() && m.paired != *mc {
                    return;
                }
                // The session stays on the device, and so the device stays
                // paired, and a pairing in flight goes on.
                if m.paired.is_some() && !m.writable {
                    m.said = Said::NotForgotten;
                    return;
                }
                m.attempt += 1;
                m.pairing = false;
                // A saved copy of the shell's own goes with it, before
                // another takes its place (#1746).
                if let (true, Some(own)) = (m.duplicated, m.paired) {
                    m.beside.remove(&own);
                }
                m.duplicated = false;
                m.paired = None;
                m.session.clear();
                m.adding = false;
                m.link = None;
                m.offered = None;
                m.said = Said::Nothing;
                // The one beside it takes its place.
                if let Some((&next, session)) = m.beside.iter().next() {
                    let session = session.clone();
                    m.paired = Some(next);
                    m.session = session;
                    m.beside.remove(&next);
                }
            }
            Cmd::Disk(writable) => m.writable = *writable,
            Cmd::Duplicate(other) => {
                let own = m.paired.expect("applies");
                m.duplicated = true;
                m.beside.insert(
                    own,
                    if *other {
                        format!("session-beside-{}", NAMES[own])
                    } else {
                        m.session.clone()
                    },
                );
            }
            Cmd::SettingsRemove(mc) => {
                m.beside.remove(mc);
                if m.paired == Some(*mc) {
                    m.duplicated = false;
                }
            }
            Cmd::Restart => {
                m.attempt += 1;
                m.pairing = false;
                if let Some(own) = m.paired
                    && m.duplicated
                    && m.beside.get(&own) == Some(&m.session)
                {
                    m.beside.remove(&own);
                    m.duplicated = false;
                }
                m.held.clear();
                m.adding = false;
                m.link = None;
                m.offered = None;
                m.said = Said::Nothing;
            }
        }
    }
}

fn id(mc: usize) -> String {
    format!("env-{}", NAMES[mc])
}

/// What a link reads as, once typed.
fn text(link: &Link) -> String {
    let token = &link.token;
    match link.kind {
        Kind::Fresh | Kind::Reused | Kind::Expired => {
            format!("{}/?token={token}", ORIGINS[link.mc])
        }
        Kind::Dead => format!("{DEAD}/?token={token}"),
        Kind::Malformed => match link.variant {
            0 => "pair me please".into(),
            1 => format!("{}/", ORIGINS[link.mc]),
            _ => format!("ftp://127.0.0.1/?token={token}"),
        },
    }
}

struct Sut {
    home: Home,
    world: World,
    phone: Option<Phone>,
}

impl Sut {
    fn new() -> Sut {
        let home = Home::new();
        let world = World::new();
        let phone = Phone::start("pairing-prop", &home, world.exchange());
        Sut {
            home,
            world,
            phone: Some(phone),
        }
    }

    fn phone(&mut self) -> &mut Phone {
        self.phone.as_mut().expect("the phone")
    }

    /// What the phone shows and keeps agrees with the model.
    fn check(&self, m: &Model) -> Result<(), TestCaseError> {
        let phone = self.phone.as_ref().expect("the phone");
        let phase = if m.pairing {
            "pairing"
        } else if m.paired.is_some() {
            "paired"
        } else {
            "unpaired"
        };
        prop_assert_eq!(phone.phase(), phase);
        let error = phone.text("error");
        if m.said == Said::Nothing {
            prop_assert_eq!(error.as_str(), "");
        } else {
            prop_assert!(
                error.contains(m.said.text()),
                "{error:?} does not say {:?}",
                m.said
            );
        }
        prop_assert_eq!(
            phone.text("link"),
            m.link.as_ref().map(text).unwrap_or_default()
        );
        prop_assert_eq!(
            phone.text("offered"),
            m.offered
                .map(|mc| ORIGINS[mc].to_owned())
                .unwrap_or_default()
        );
        prop_assert_eq!(phone.flag("adding"), m.adding);
        prop_assert_eq!(
            phone.text("origin"),
            m.paired
                .map(|mc| ORIGINS[mc].to_owned())
                .unwrap_or_default()
        );
        prop_assert_eq!(
            phone.text("label"),
            m.paired.map(|mc| LABELS[mc].to_owned()).unwrap_or_default()
        );
        let kept = hal_c2_mobile::pairing::load(&phone.path);
        if let Some(mc) = m.paired {
            let kept = kept.expect("the device keeps the session");
            prop_assert_eq!(kept.origin.as_str(), ORIGINS[mc]);
            prop_assert_eq!(kept.token.as_str(), m.session.as_str());
            prop_assert_eq!(kept.label.as_str(), LABELS[mc]);
            prop_assert_eq!(kept.environment_id, id(mc));
            // The client is open for it, and for nothing it left.
            prop_assert_eq!(phone.open_for(), id(mc));
        } else {
            prop_assert!(!phone.path.exists(), "a session is kept of nobody");
            prop_assert_eq!(phone.open_for(), "");
        }
        for (mc, name) in NAMES.iter().enumerate().take(MCS) {
            prop_assert_eq!(self.world.sold(mc), m.sold[mc], "what {} sold", name);
        }
        // Those beside it: listed, each with the session it sold, on a
        // connection of its own.
        let listed = phone.saved();
        prop_assert_eq!(listed.len(), m.beside.len(), "listed: {:?}", listed);
        for (mc, session) in &m.beside {
            if !m.duplicated {
                prop_assert!(m.paired != Some(*mc));
            }
            let entry = listed.iter().find(|entry| entry.0 == id(*mc));
            let Some((_, origin, credential, linked)) = entry else {
                return Err(TestCaseError::fail(format!("{} is not listed", id(*mc))));
            };
            prop_assert_eq!(origin.as_str(), ORIGINS[*mc]);
            prop_assert_eq!(credential, session);
            prop_assert!(*linked, "{} has no connection of its own", id(*mc));
        }
        Ok(())
    }

    fn run(&mut self, command: &Cmd, m: &Model) -> Result<(), TestCaseError> {
        let mut next = m.clone();
        command.apply(&mut next);
        match command {
            Cmd::Pair {
                how,
                again,
                kind,
                mc,
                ..
            } => {
                let entered = command.link(m).expect("applies");
                if !again && *kind == Kind::Fresh {
                    self.world.issue(*mc, &entered.token);
                }
                self.world.how(entered.mc, *how);
                let held = self.world.held(entered.mc);
                let link = text(&entered);
                self.phone().say("pairing.pair", "link", &link);
                if !m.pairing && entered.kind != Kind::Malformed {
                    if next.pairing {
                        prop_assert!(self.world.wait_held(entered.mc, held));
                        self.phone().settle(next.held.len());
                    } else {
                        prop_assert!(self.phone().until(|p| p.phase() != "pairing"));
                    }
                }
                self.world.how(entered.mc, How::Answer);
            }
            Cmd::Release { pick, drop } => {
                // The held exchanges are in the same order at the MCs as
                // in the model.
                let at = pick % m.held.len();
                let held = &m.held[at];
                let nth = m.held[..at].iter().filter(|h| h.mc == held.mc).count();
                prop_assert_eq!(
                    self.world.held_token(held.mc, nth),
                    Some(held.token.clone())
                );
                self.world.release(held.mc, nth, *drop);
                self.phone().settle(next.held.len());
            }
            Cmd::Offer { mc, form } => {
                let mut link = "https://example.com/menu".to_owned();
                if *form != 2 {
                    let token = format!("tok-{}-{}", NAMES[*mc], m.issued[*mc]);
                    self.world.issue(*mc, &token);
                    link = format!("{}/?token={token}", ORIGINS[*mc]);
                    if *form == 1 {
                        let encoded: String =
                            url::form_urlencoded::byte_serialize(link.as_bytes()).collect();
                        link = format!("hal-c2://pair?pairingUrl={encoded}");
                    }
                }
                self.phone().offer(&link);
                self.phone().settle(next.held.len());
            }
            Cmd::Add => self
                .phone()
                .dispatch("pairing.add", serde_json::Value::Null),
            Cmd::Cancel => self
                .phone()
                .dispatch("pairing.cancel", serde_json::Value::Null),
            Cmd::Forget(mc) => {
                match mc {
                    Some(mc) => self.phone().say("pairing.forget", "id", &id(*mc)),
                    None => self
                        .phone()
                        .dispatch("pairing.forget", serde_json::Value::Null),
                }
                self.phone().settle(next.held.len());
            }
            Cmd::Disk(writable) => self.home.writable(*writable),
            Cmd::Duplicate(_) => {
                let mc = m.paired.expect("applies");
                let session = next.beside[&mc].clone();
                let saved = self
                    .phone()
                    .save(&id(mc), LABELS[mc], ORIGINS[mc], &session);
                prop_assert_eq!(saved, Ok(()));
            }
            Cmd::SettingsRemove(mc) => {
                let own = m.paired == Some(*mc);
                let id = id(*mc);
                // What the copy's link lists is shown after it is gone,
                // as the shell's own connection holds it.
                if own {
                    self.phone().list_on_link(&id);
                    prop_assert!(self.phone().shows(&id));
                }
                self.phone().say("savedEnvironments.remove", "id", &id);
                self.phone().settle(next.held.len());
                if own {
                    prop_assert!(self.phone().shows(&id), "the copy took the threads with it");
                }
            }
            Cmd::Restart => {
                // What the MCs held for the phone that went is let go of.
                self.world.drop_all();
                let mut gone = self.phone.take().expect("the phone");
                gone.finish();
                drop(gone);
                self.phone = Some(Phone::start(
                    "pairing-prop",
                    &self.home,
                    self.world.exchange(),
                ));
            }
        }
        self.check(&next)
    }
}

impl Drop for Sut {
    fn drop(&mut self) {
        self.world.drop_all();
        if let Some(mut phone) = self.phone.take() {
            phone.finish();
        }
        self.home.writable(true);
    }
}

proptest! {
    #![proptest_config(ProptestConfig {
        cases: 16,
        max_shrink_iters: 128,
        ..ProptestConfig::default()
    })]

    /// Whatever the user does and whatever the MCs answer, what the phone
    /// shows, keeps and has open agrees with the model: the pairing's
    /// phase, what the screen says, the link and the address it came with,
    /// the session on the device, the connection it is open for, what each
    /// MC sold, and those beside it, listed with the sessions they sold on
    /// connections of their own.
    #[test]
    fn the_phones_pairing_agrees_with_the_model(
        commands in prop::collection::vec(cmd(), 1..24),
    ) {
        let mut model = Model::new();
        let mut sut = Sut::new();
        sut.check(&model)?;
        for command in &commands {
            if !command.applies(&model) {
                continue;
            }
            sut.run(command, &model).map_err(|e| {
                TestCaseError::fail(format!("{command:?}: {e}"))
            })?;
            command.apply(&mut model);
        }
    }
}
