//! mobile-qt's McClientRenewal regression and property: a credential about to
//! run out is renewed before the request or the reconnect that needs it, a
//! refused renewal fails only a request (a reconnect connects regardless), a
//! request never opens or closes a socket, and a renewal moves the expiry on.
//! (The C++ property's second client and `call` routing are the shell's, covered
//! beside it.)

#[allow(dead_code)]
mod fake_mc;

use std::cell::RefCell;
use std::rc::Rc;
use std::sync::mpsc::{Receiver, channel};
use std::time::Duration;

use chrono::{TimeDelta, Utc};
use fake_mc::{Event, FakeMc, Seen, TOKEN};
use hal_c2_mc::{McClient, Phase};
use proptest::prelude::*;
use serde_json::json;

const PATIENCE: Duration = Duration::from_secs(10);

struct Side {
    client: McClient,
    mc: FakeMc,
    events: Receiver<Event>,
    renewals: usize,
    sockets: usize,
    /// The last socket the MC saw open, and the last a frame came in on.
    socket: Option<u64>,
    sent_on: Option<u64>,
}

impl Side {
    fn open() -> Side {
        let (sender, events) = channel();
        let mc = FakeMc::start(sender.clone());
        let handle = hal_c2_mc::spawn(move |event| {
            let _ = sender.send(Event::Client(event));
        });
        let client = McClient::new(handle);
        client.set_retry_delays(vec![Duration::from_millis(1)]);
        client.open(mc.origin.clone(), TOKEN);
        let mut side = Side {
            client,
            mc,
            events,
            renewals: 0,
            sockets: 0,
            socket: None,
            sent_on: None,
        };
        side.until(|side| side.client.is_ready());
        side
    }

    /// Hands the owner what the connection says, counting what the MC saw,
    /// until `done`.
    fn until(&mut self, mut done: impl FnMut(&Side) -> bool) {
        while !done(self) {
            match self
                .events
                .recv_timeout(PATIENCE)
                .expect("the connection or the MC said nothing")
            {
                Event::Client(event) => self.client.deliver(event),
                Event::Mc(Seen::Renew { .. }) => self.renewals += 1,
                Event::Mc(Seen::Socket { socket, .. }) => {
                    self.sockets += 1;
                    self.socket = Some(socket);
                }
                Event::Mc(Seen::Text { socket, .. }) => self.sent_on = Some(socket),
                Event::Mc(_) => {}
            }
        }
    }

    /// One HTTP request: whether it was refused, and why.
    fn post(&mut self) -> Option<String> {
        let slot = Rc::new(RefCell::new(None));
        let put = slot.clone();
        self.client
            .post("/api/auth/session", json!({}), move |result| {
                *put.borrow_mut() = Some(result.err().map(|e| e.message));
            });
        self.until(|_| slot.borrow().is_some());
        slot.take().unwrap()
    }

    /// Replaces the socket; returns once the new one is ready.
    fn reconnect(&mut self) {
        let before = self.sockets;
        self.client.reconnect();
        self.until(|side| side.client.is_ready() && side.sockets > before);
    }
}

/// A client whose MC took the bare token reconnected with it unrenewed.
#[test]
fn a_bare_token_is_renewed_before_it_reconnects() {
    let mut side = Side::open();
    side.client
        .set_credential_expiry(Some(Utc::now() + TimeDelta::seconds(60)));
    side.reconnect();
    assert_eq!(side.renewals, 1);
    assert_eq!(side.client.credential_expiry(), Some(side.mc.renewed_to()));
}

/// A renewal the MC refuses does not keep the client from connecting.
#[test]
fn a_refused_renewal_still_reconnects() {
    let mut side = Side::open();
    side.mc.set_refuse_renewals(true);
    let soon = Utc::now() + TimeDelta::seconds(60);
    side.client.set_credential_expiry(Some(soon));
    side.reconnect();
    assert_eq!(side.renewals, 1);
    assert_eq!(side.client.credential_expiry(), Some(soon));
    assert_eq!(side.client.phase(), Phase::Ready);
}

/// A renewal the MC takes and never answers does not keep the client from
/// connecting either: it times out like a request of an attempt does, and
/// reads as refused. `until` waits on the new socket, not on a clock; its
/// patience only bounds a failure.
#[test]
fn an_unanswered_renewal_still_reconnects() {
    let mut side = Side::open();
    side.mc.set_hold_renewals(true);
    let soon = Utc::now() + TimeDelta::seconds(60);
    side.client.set_credential_expiry(Some(soon));
    side.reconnect();
    assert_eq!(side.renewals, 1);
    assert_eq!(side.client.credential_expiry(), Some(soon));
    assert_eq!(side.client.phase(), Phase::Ready);
}

/// A reconnect waiting on a renewal is for the session it was asked in: when
/// the client closes and opens the same MC with the same token meanwhile, the
/// renewal's answer leaves the reopened socket alone.
#[test]
fn a_reconnect_left_behind_drops_no_later_socket() {
    let mut side = Side::open();
    side.mc.set_hold_renewals(true);
    let soon = Utc::now() + TimeDelta::seconds(60);
    side.client.set_credential_expiry(Some(soon));
    side.client.reconnect();
    side.until(|side| side.renewals == 1);

    side.client.close();
    let before = side.sockets;
    side.client.open(side.mc.origin.clone(), TOKEN);
    side.until(|side| side.client.is_ready() && side.sockets > before);
    let reopened = side.socket;
    let sockets = side.sockets;

    // A request joins the renewal still held for this MC and token, so it is
    // answered after the reconnect's waiter has run.
    assert!(side.post().is_some());
    side.sent_on = None;
    let slot = Rc::new(RefCell::new(None));
    let put = slot.clone();
    side.client
        .call("env-1", "server.getConfig", json!({}), move |result| {
            *put.borrow_mut() = Some(result);
        });
    side.until(|side| side.sent_on.is_some() || slot.borrow().is_some());
    assert_eq!(slot.take(), None, "the call found no socket to go on");
    assert_eq!(side.sent_on, reopened);
    assert_eq!(side.sockets, sockets);
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Expiry {
    Never,
    Soon,
    Later,
}

#[derive(Clone, Debug)]
enum Action {
    SetExpiry(Expiry),
    SetRenewal(bool),
    Post,
    Reconnect,
}

fn action() -> impl Strategy<Value = Action> {
    prop_oneof![
        prop_oneof![Just(Expiry::Never), Just(Expiry::Soon), Just(Expiry::Later)]
            .prop_map(Action::SetExpiry),
        any::<bool>().prop_map(Action::SetRenewal),
        Just(Action::Post),
        Just(Action::Post),
        Just(Action::Reconnect),
    ]
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(12))]

    #[test]
    fn a_credential_is_renewed_before_what_needs_it(
        actions in proptest::collection::vec(action(), 1..10)
    ) {
        let mut side = Side::open();
        let (mut expiry, mut renews, mut renewals) = (Expiry::Never, true, 0);
        for action in actions {
            let sockets = side.sockets;
            match action {
                Action::SetExpiry(next) => {
                    expiry = next;
                    side.client.set_credential_expiry(match next {
                        Expiry::Never => None,
                        Expiry::Soon => Some(Utc::now() + TimeDelta::seconds(60)),
                        Expiry::Later => Some(Utc::now() + TimeDelta::days(7)),
                    });
                }
                Action::SetRenewal(next) => {
                    renews = next;
                    side.mc.set_refuse_renewals(!next);
                }
                Action::Post => {
                    let refused = expiry == Expiry::Soon && !renews;
                    let error = side.post();
                    prop_assert_eq!(error.is_some(), refused, "{:?}", error);
                    if let Some(error) = error {
                        prop_assert!(error.contains("could not be renewed"), "{}", error);
                    }
                    // It fails alone, and opens or closes no socket.
                    prop_assert!(side.client.is_ready());
                    prop_assert_eq!(side.sockets, sockets);
                    if expiry == Expiry::Soon {
                        renewals += 1;
                        if renews {
                            expiry = Expiry::Later;
                        }
                    }
                }
                Action::Reconnect => {
                    side.reconnect();
                    if expiry == Expiry::Soon {
                        renewals += 1;
                        if renews {
                            expiry = Expiry::Later;
                        }
                    }
                }
            }
            prop_assert_eq!(side.renewals, renewals);
            let at = side.client.credential_expiry();
            match expiry {
                Expiry::Never => prop_assert!(at.is_none()),
                Expiry::Soon => prop_assert!(at.unwrap() < Utc::now() + TimeDelta::days(1)),
                Expiry::Later => prop_assert!(at.unwrap() > Utc::now() + TimeDelta::days(1)),
            }
        }
    }
}
