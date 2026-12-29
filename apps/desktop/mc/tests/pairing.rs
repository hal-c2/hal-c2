//! Pairing against an MC in the test's process: the token is spent once, and
//! only on an MC this client speaks to.

// Shared with connection.rs, which drives the socket half.
#[allow(dead_code)]
mod fake_mc;
#[allow(dead_code)]
mod tls_mc;

use std::io::{Read, Write};
use std::net::TcpListener;
use std::sync::mpsc::{Receiver, channel};

use fake_mc::{Event, FakeMc, PAIRING_TOKEN, Seen, TOKEN};
use hal_c2_mc::pairing::{Client, Link, Outcome, Pairing, exchange, read_link, untrusted};
use tls_mc::{Greeted, Heard, Machine};
use tokio::net::TcpSocket;

fn start() -> (FakeMc, Receiver<Event>, String) {
    let (events, seen) = channel();
    let mc = FakeMc::start(events);
    let origin = mc.origin.origin().ascii_serialization();
    (mc, seen, origin)
}

fn link(origins: &[&str]) -> Link {
    Link {
        origins: origins.iter().map(|o| o.to_string()).collect(),
        token: PAIRING_TOKEN.into(),
    }
}

fn client() -> Client {
    Client {
        label: "Desk top".into(),
        device_type: "desktop".into(),
        os: "linux".into(),
    }
}

/// The exchanges the MC saw so far: it tells before it answers, so every one
/// a finished exchange made is in.
fn exchanges(seen: &Receiver<Event>) -> Vec<String> {
    seen.try_iter()
        .filter_map(|event| match event {
            Event::Mc(Seen::Exchange { form }) => Some(form),
            _ => None,
        })
        .collect()
}

/// An origin nothing listens at, while its socket is kept: it holds the port, or the next
/// server to ask for a free one, another test's, could be given it and answer.
fn closed_origin() -> (TcpSocket, String) {
    let held = TcpSocket::new_v4().unwrap();
    held.bind(([127, 0, 0, 1], 0).into()).expect("a free port");
    let origin = format!("http://{}", held.local_addr().unwrap());
    (held, origin)
}

#[test]
fn a_link_pairs_once_and_says_who_the_client_is() {
    let (_mc, seen, origin) = start();
    let paired = exchange(&link(&[&origin]), &client());
    assert_eq!(paired.outcome, Outcome::Paired);
    assert_eq!(paired.token, TOKEN);
    // The MC's expires_in (3600 from the fake) counted from its answer.
    let expires = paired.expires_at.expect("the MC said when it runs out");
    let left = (expires - chrono::Utc::now()).num_seconds();
    assert!((3500..=3600).contains(&left), "{left}s left");
    assert_eq!(paired.origin, origin);
    assert_eq!(paired.descriptor["environmentId"], "env-1");
    let forms = exchanges(&seen);
    assert_eq!(forms.len(), 1);
    for field in [
        "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Atoken-exchange",
        "subject_token=pair-once",
        "client_label=Desk+top",
        "client_device_type=desktop",
        "client_os=linux",
    ] {
        assert!(
            forms[0].split('&').any(|f| f == field),
            "{field} in {}",
            forms[0]
        );
    }

    // Spent: the MC turns it down, and no token comes back.
    let again = exchange(&link(&[&origin]), &client());
    assert_eq!(again.outcome, Outcome::Refused);
    assert!(again.token.is_empty());
    assert_eq!(again.expires_at, None);
}

#[test]
fn an_mc_of_another_protocol_is_never_sent_the_token() {
    let (mc, seen, origin) = start();
    mc.set_protocol(4);
    let result = exchange(&link(&[&origin]), &client());
    assert_eq!(result.outcome, Outcome::Incompatible);
    assert_eq!(result.descriptor["orchestrationProtocolVersion"], 4);
    assert!(exchanges(&seen).is_empty());
}

#[test]
fn an_origin_that_does_not_answer_passes_to_the_next() {
    let (_mc, _seen, origin) = start();
    let (_held, closed) = closed_origin();
    let result = exchange(&link(&[&closed, &origin]), &client());
    assert_eq!(result.outcome, Outcome::Paired);
    assert_eq!(result.origin, origin);

    let none = exchange(&link(&[&closed]), &client());
    assert_eq!(none.outcome, Outcome::Unreachable);
    assert_eq!(none.origin, closed);
}

#[test]
fn something_else_answering_is_not_an_mc_and_stands() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let other = format!("http://127.0.0.1:{}", listener.local_addr().unwrap().port());
    std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut request = [0u8; 4096];
        let _ = stream.read(&mut request);
        let body = "<html>a router</html>";
        let _ = write!(
            stream,
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
    });
    let (_mc, seen, origin) = start();
    let result = exchange(&link(&[&other, &origin]), &client());
    assert_eq!(result.outcome, Outcome::NotMc);
    assert_eq!(result.origin, other);
    assert!(exchanges(&seen).is_empty());
}

#[test]
fn an_mc_that_is_still_starting_is_worth_another_try() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let starting = format!("http://127.0.0.1:{}", listener.local_addr().unwrap().port());
    std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut request = [0u8; 4096];
        let _ = stream.read(&mut request);
        let _ = write!(
            stream,
            "HTTP/1.1 503 Service Unavailable\r\nRetry-After: 5\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        );
    });
    let (_mc, seen, origin) = start();
    let result = exchange(&link(&[&starting, &origin]), &client());
    assert_eq!(result.outcome, Outcome::Unreachable);
    assert_eq!(result.origin, starting);
    assert!(exchanges(&seen).is_empty());
}

/// Pairs with the address of `machine` typed without a scheme, which is tried
/// over HTTPS and then without encryption.
fn pair_without_a_scheme(machine: &Machine) -> Pairing {
    let link = read_link(&format!("{}/pair#token={PAIRING_TOKEN}", machine.address())).unwrap();
    assert_eq!(
        link.origins,
        [
            format!("https://{}", machine.address()),
            format!("http://{}", machine.address())
        ]
    );
    exchange(&link, &client())
}

#[test]
fn an_untrusted_certificate_stops_there_and_sends_nothing_in_the_clear() {
    let machine = Machine::start(Greeted::SelfSigned);
    let result = pair_without_a_scheme(&machine);
    // Nothing without encryption, nothing inside it either: the token is
    // unspent.
    assert_eq!(
        machine.heard(),
        Heard {
            greetings: 1,
            ..Heard::default()
        }
    );
    assert_eq!(result.outcome, Outcome::Untrusted);
    assert_eq!(result.origin, format!("https://{}", machine.address()));
    assert!(result.token.is_empty());
    assert_eq!(
        untrusted(&result.origin),
        format!(
            "The certificate at {0} is not trusted on this device, so pairing stopped. To pair without encryption, write the address out as http://{0}.",
            machine.address()
        )
    );
}

#[test]
fn an_untrusted_certificate_is_not_passed_on_to_another_mc() {
    let machine = Machine::start(Greeted::SelfSigned);
    let (_mc, seen, origin) = start();
    let https = format!("https://{}", machine.address());
    let result = exchange(&link(&[&https, &origin]), &client());
    assert_eq!(result.outcome, Outcome::Untrusted);
    assert_eq!(result.origin, https);
    assert_eq!(seen.try_iter().count(), 0, "the other MC was asked nothing");
}

#[test]
fn an_address_with_its_scheme_written_is_asked_only_that_way() {
    let machine = Machine::start(Greeted::SelfSigned);
    let https = format!("https://{}", machine.address());
    assert_eq!(
        exchange(&link(&[&https]), &client()).outcome,
        Outcome::Untrusted
    );
    // Written out, plain HTTP is what the user means.
    let http = format!("http://{}", machine.address());
    let paired = exchange(&link(&[&http]), &client());
    assert_eq!(
        (paired.outcome, paired.origin.as_str()),
        (Outcome::Paired, http.as_str())
    );
    let heard = machine.heard();
    assert_eq!((heard.greetings, heard.plain.len()), (1, 2));
}

#[test]
fn a_machine_that_speaks_no_https_is_paired_with_over_plain_http() {
    // Reset is what a plain-HTTP MC does with a TLS greeting; other servers
    // close, or answer it in plain HTTP.
    for greeted in [Greeted::Reset, Greeted::Closed, Greeted::PlainHttp] {
        let machine = Machine::start(greeted);
        let paired = pair_without_a_scheme(&machine);
        assert_eq!(paired.outcome, Outcome::Paired, "{greeted:?}");
        assert_eq!(paired.origin, format!("http://{}", machine.address()));
        let heard = machine.heard();
        assert_eq!((heard.greetings, heard.plain.len()), (1, 2), "{greeted:?}");
    }
}

#[test]
fn a_tls_answer_that_breaks_off_is_not_retried_in_the_clear() {
    let machine = Machine::start(Greeted::ClosedMidway);
    let result = pair_without_a_scheme(&machine);
    assert_eq!(result.outcome, Outcome::Unreachable);
    assert_eq!(result.origin, format!("https://{}", machine.address()));
    assert_eq!(machine.heard().plain, Vec::<String>::new());
}
