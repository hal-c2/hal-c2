//! Pairing with an MC from a link its operator made (`mix hal_c2.pair`, the
//! Connections page), ported from apps/desktop-qt's `PairingExchange`: what a
//! client that pairs by itself does before it connects. Blocking: run
//! [`exchange`] off the UI thread.

use std::time::Duration;

use chrono::{DateTime, Utc};
use serde_json::{Map, Value};
use url::Url;

use crate::PROTOCOL;
use crate::reach::{Got, Reach};

const TIMEOUT: Duration = Duration::from_secs(5);
/// A QR code holds under 3000 characters, and a pairing link a fraction of
/// that. The cap is on the link itself, in UTF-16 units (what the Qt client
/// counts); the app's own link wraps it percent-encoded, so it is let longer.
const LONGEST_INVITATION: usize = 2048;
/// A unit costs at most nine characters once encoded: three UTF-8 bytes for a
/// BMP character, and six for each half of a surrogate pair (four bytes,
/// twelve characters, over two units). The wrapper's cap is a bound on
/// everything it carries, not only the link: a worst-case encoded link leaves
/// it about forty characters for any other query items, and the app's own
/// wrapper has none.
const LONGEST_WRAPPED_INVITATION: usize = 9 * LONGEST_INVITATION + 64;

fn units(text: &str) -> usize {
    text.encode_utf16().count()
}

/// Where a link says the MC is, in the order to try (`scheme://host[:port]`),
/// and its single-use token.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Link {
    pub origins: Vec<String>,
    pub token: String,
}

/// Reads what the user entered: an http(s) address whose `token` is in the
/// fragment or the query. An address typed without a scheme is tried over
/// HTTPS, then over plain HTTP, which is what an MC on the LAN serves.
/// Nothing when it names no host or no token.
pub fn read_link(entered: &str) -> Option<Link> {
    let text = entered.trim();
    let has_scheme = has_scheme(text);
    let text = if has_scheme {
        text.to_owned()
    } else {
        format!("https://{}", text.trim_start_matches('/'))
    };
    let url = Url::parse(&text).ok()?;
    let scheme = url.scheme().to_owned();
    if !matches!(scheme.as_str(), "http" | "https") || url.host_str().is_none_or(str::is_empty) {
        return None;
    }
    let token = |part: Option<&str>| {
        url::form_urlencoded::parse(part.unwrap_or_default().as_bytes())
            .find(|(name, _)| name == "token")
            .map(|(_, value)| value.trim().to_owned())
            .filter(|t| !t.is_empty())
    };
    let token = token(url.fragment()).or_else(|| token(url.query()))?;
    let schemes = if has_scheme {
        vec![scheme]
    } else {
        vec!["https".to_owned(), "http".to_owned()]
    };
    // A port is written once and means the same for each scheme tried, but a
    // URL drops its own scheme's default (`:443` over https), so what was
    // written is read off whichever scheme keeps it.
    let port = url.port().or_else(|| {
        let other = text.replacen("https://", "http://", 1);
        Url::parse(&other).ok()?.port()
    });
    let origins = schemes
        .into_iter()
        .filter_map(|scheme| {
            let mut origin = url.clone();
            origin.set_scheme(&scheme).ok()?;
            // The port the user wrote stays, even the other scheme's default.
            origin.set_port(port).ok()?;
            Some(origin.origin().ascii_serialization())
        })
        .collect();
    Some(Link { origins, token })
}

fn has_scheme(text: &str) -> bool {
    let Some((scheme, _)) = text.split_once("://") else {
        return false;
    };
    let mut chars = scheme.chars();
    chars.next().is_some_and(|c| c.is_ascii_alphabetic())
        && chars.all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '.' | '-'))
}

/// A pairing link the user did not write: what a camera read off a QR code,
/// or what another app opened this one with.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Invitation {
    /// The pairing link itself, as the user would have entered it.
    pub link: String,
    /// The MC it would pair with, to say to the user before anything is sent
    /// there: its scheme, host and port, the host in ASCII so that a name
    /// made to look like another shows as what it is (`xn--…`).
    pub address: String,
}

/// Reads such a text: a pairing link written out in full
/// (`http(s)://<address>/pair#token=…`, what an MC's QR code holds), or the
/// app's own link to one, `hal-c2://pair?pairingUrl=<that link,
/// percent-encoded>`. Stricter than [`read_link`], since nobody chose this
/// text: the scheme is never guessed and only http and https pass, the
/// address carries no user name, and the app's link holds exactly one
/// `pairingUrl`, decoded once, which is not itself an app link.
pub fn read_invitation(received: &str) -> Option<Invitation> {
    let mut text = received.trim().to_owned();
    if text.is_empty() || units(&text) > LONGEST_WRAPPED_INVITATION {
        return None;
    }
    let mut url = Url::parse(&text).ok()?;
    if url.scheme() == "hal-c2" {
        let path = url.path();
        if !url
            .host_str()
            .is_some_and(|h| h.eq_ignore_ascii_case("pair"))
            || !url.username().is_empty()
            || url.password().is_some()
            || url.port().is_some()
            || !(path.is_empty() || path == "/")
        {
            return None;
        }
        // Two of them is one for the user to read and one to be used.
        let carried: Vec<String> = url
            .query_pairs()
            .filter(|(name, _)| name == "pairingUrl")
            .map(|(_, value)| value.into_owned())
            .collect();
        let [carried] = carried.as_slice() else {
            return None;
        };
        text = carried.trim().to_owned();
        url = Url::parse(&text).ok()?;
    }
    if text.is_empty() || units(&text) > LONGEST_INVITATION {
        return None;
    }
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none_or(str::is_empty)
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return None;
    }
    // With its scheme written, the link has the one origin read_link gives it.
    let address = read_link(&text)?.origins.into_iter().next()?;
    Some(Invitation {
        link: text,
        address,
    })
}

/// What the client says about itself in the exchange; the MC lists it among
/// its clients (apps/server-ex auth.ex).
#[derive(Clone, Debug, Default)]
pub struct Client {
    pub label: String,
    /// desktop | mobile | tablet
    pub device_type: String,
    /// Left out when empty.
    pub os: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Outcome {
    Paired,
    /// Nothing answered at any of the link's origins, or an MC that is still starting did.
    Unreachable,
    /// The machine answered over HTTPS with a certificate this device does
    /// not trust. The token is unspent, and was sent nowhere.
    Untrusted,
    /// Something answered that does not describe itself as an MC.
    NotMc,
    /// An MC of another protocol than [`PROTOCOL`].
    Incompatible,
    /// The MC turned the token down: spent, expired, or not its own.
    Refused,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Pairing {
    pub outcome: Outcome,
    /// The origin that answered; the first one tried when none did.
    pub origin: String,
    /// The new session's access token, when paired.
    pub token: String,
    /// The MC's descriptor (environmentId, label,
    /// orchestrationProtocolVersion), once an MC answered.
    pub descriptor: Map<String, Value>,
    /// When the token runs out, when the MC said (`expires_in` at
    /// the exchange, counted from when it answered).
    pub expires_at: Option<DateTime<Utc>>,
}

/// Whether a pairing exchange with `origin` goes direct, never
/// through the environment's proxy: every plain-HTTP origin (the
/// single-use token travels in its body, where a proxy could
/// read it, as the desktop-qt host's direct fetch never let one)
/// and every loopback origin. A remote HTTPS origin keeps the
/// proxy: its body is inside TLS the platform verifier checks,
/// and the proxy may be the only route to it.
pub fn direct_route(origin: &str) -> bool {
    let Ok(url) = Url::parse(origin) else {
        return true;
    };
    if url.scheme() != "https" {
        return true;
    }
    match url.host() {
        Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
        Some(url::Host::Ipv6(ip)) => {
            ip.is_loopback() || ip.to_ipv4_mapped().is_some_and(|v4| v4.is_loopback())
        }
        Some(url::Host::Domain(domain)) => domain.eq_ignore_ascii_case("localhost"),
        None => true,
    }
}

/// Finds the MC among the link's origins by its descriptor
/// (`/.well-known/hal-c2/environment`) and spends the token on a session
/// there (`/oauth/token`). The token is only sent to an MC this client can
/// speak to, so every other outcome leaves it unspent. Only an origin that
/// does not answer at all passes the question on to the next, and an HTTPS
/// one only when nothing there speaks HTTPS ([`speaks_no_https`]): the next
/// may be the same machine without encryption. An answer of any kind stands.
pub fn exchange(link: &Link, client: &Client) -> Pairing {
    exchange_within(TIMEOUT, link, client)
}

fn exchange_within(timeout: Duration, link: &Link, client: &Client) -> Pairing {
    let first = link.origins.first().cloned().unwrap_or_default();
    let result = |outcome, origin: &str, descriptor| Pairing {
        outcome,
        origin: origin.to_owned(),
        token: String::new(),
        descriptor,
        expires_at: None,
    };
    for origin in &link.origins {
        // An agent for each: a proxy setting belongs to a whole agent, so
        // none can both keep a plain-HTTP token away from an inherited proxy
        // and reach a remote HTTPS MC through one (see `direct_route`).
        let reach = Reach::new(origin);
        let agent = reach.agent(timeout, direct_route(origin));
        let asked = agent
            .get(format!("{origin}/.well-known/hal-c2/environment"))
            .call();
        let (status, body) = match asked {
            Ok(response) => read(response),
            Err(error) if !is_https(origin) || speaks_no_https(&agent, &reach, origin, &error) => {
                continue;
            }
            Err(error) => return result(failure(origin, &reach, &error), origin, Map::new()),
        };
        // An MC that is still starting: the link is good, and worth another try.
        if status == 503 {
            return result(Outcome::Unreachable, origin, Map::new());
        }
        let descriptor: Map<String, Value> = serde_json::from_slice(&body).unwrap_or_default();
        let named = descriptor
            .get("environmentId")
            .and_then(Value::as_str)
            .is_some_and(|id| !id.is_empty());
        let protocol = descriptor
            .get("orchestrationProtocolVersion")
            .and_then(Value::as_f64);
        let Some(protocol) = protocol.filter(|_| (200..300).contains(&status) && named) else {
            return result(Outcome::NotMc, origin, Map::new());
        };
        if protocol != PROTOCOL as f64 {
            return result(Outcome::Incompatible, origin, descriptor);
        }
        return spend(&agent, &reach, origin, link, client, descriptor);
    }
    result(Outcome::Unreachable, &first, Map::new())
}

fn spend(
    agent: &ureq::Agent,
    reach: &Reach,
    origin: &str,
    link: &Link,
    client: &Client,
    descriptor: Map<String, Value>,
) -> Pairing {
    let mut form = url::form_urlencoded::Serializer::new(String::new());
    form.append_pair(
        "grant_type",
        "urn:ietf:params:oauth:grant-type:token-exchange",
    )
    .append_pair(
        "subject_token_type",
        "urn:hal-c2:params:oauth:token-type:environment-bootstrap",
    )
    .append_pair("subject_token", &link.token)
    .append_pair("client_label", &client.label)
    .append_pair("client_device_type", &client.device_type);
    if !client.os.is_empty() {
        form.append_pair("client_os", &client.os);
    }
    let sent = agent
        .post(format!("{origin}/oauth/token"))
        .content_type("application/x-www-form-urlencoded")
        .send(form.finish());
    let mut pairing = Pairing {
        outcome: Outcome::Refused,
        origin: origin.to_owned(),
        token: String::new(),
        descriptor,
        expires_at: None,
    };
    match sent.map(read) {
        Err(error) => pairing.outcome = failure(origin, reach, &error),
        Ok((status, body)) => {
            let answered: Option<Value> = serde_json::from_slice(&body).ok();
            let token = answered
                .as_ref()
                .and_then(|v| v.get("access_token")?.as_str().map(str::to_owned))
                .unwrap_or_default();
            if (200..300).contains(&status) && !token.is_empty() {
                pairing.outcome = Outcome::Paired;
                pairing.token = token;
                pairing.expires_at = answered
                    .as_ref()
                    .and_then(|v| v.get("expires_in"))
                    .and_then(Value::as_f64)
                    .and_then(|secs| chrono::Duration::try_seconds(secs as i64))
                    .and_then(|within| Utc::now().checked_add_signed(within));
            }
        }
    }
    pairing
}

/// What the user is told of [`Outcome::Untrusted`], in the same words
/// wherever a pairing is shown.
pub fn untrusted(origin: &str) -> String {
    let address = origin.split_once("://").map_or(origin, |(_, rest)| rest);
    format!(
        "The certificate at {address} is not trusted on this device, so pairing stopped. To pair without encryption, write the address out as http://{address}."
    )
}

/// Whether a request failed because the certificate it was shown did not
/// pass this device's checks.
pub fn untrusted_certificate(error: &ureq::Error) -> bool {
    let fault = match error {
        ureq::Error::Io(io) => io.get_ref().and_then(|e| e.downcast_ref()),
        ureq::Error::Rustls(fault) => Some(fault),
        _ => None,
    };
    matches!(fault, Some(rustls::Error::InvalidCertificate(_)))
}

fn is_https(origin: &str) -> bool {
    origin.starts_with("https://")
}

/// Whether a request to the HTTPS `origin` failed because nothing there
/// speaks HTTPS. Whatever cannot be told apart from a machine that does is
/// not: the next origin would be sent the token in the clear.
fn speaks_no_https(agent: &ureq::Agent, reach: &Reach, origin: &str, error: &ureq::Error) -> bool {
    use std::io::ErrorKind;
    match reach.got() {
        // Refused, unreachable, or no answer to the connection. Behind a
        // proxy that is the proxy's word, or the proxy itself.
        Got::Nowhere => !agent.config().proxy().is_some_and(|proxy| {
            origin
                .parse()
                .is_ok_and(|origin| !proxy.is_no_proxy(&origin))
        }),
        // Hung up on the greeting, as a plain-HTTP MC does (Bandit takes it
        // for a client on the wrong port).
        Got::Connected => matches!(
            error,
            ureq::Error::Io(io) if matches!(
                io.kind(),
                ErrorKind::UnexpectedEof
                    | ErrorKind::ConnectionReset
                    | ErrorKind::ConnectionAborted
                    | ErrorKind::BrokenPipe
            )
        ),
        Got::NotTls => true,
        Got::Tls => false,
    }
}

/// What a request to `origin` that got no answer comes to.
fn failure(origin: &str, reach: &Reach, error: &ureq::Error) -> Outcome {
    // The certificate of a proxy on the way is not the machine's.
    if is_https(origin) && reach.got() == Got::Tls && untrusted_certificate(error) {
        Outcome::Untrusted
    } else {
        Outcome::Unreachable
    }
}

/// An answer's status and body.
fn read(mut response: ureq::http::Response<ureq::Body>) -> (u16, Vec<u8>) {
    let status = response.status().as_u16();
    let body = response.body_mut().read_to_vec().unwrap_or_default();
    (status, body)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_remote_https_origin_keeps_the_environment_proxy() {
        // Plain HTTP anywhere, and loopback on either scheme, is
        // direct; a remote HTTPS MC may only be reachable through
        // the proxy, and its token body is inside checked TLS.
        for direct in [
            "http://192.168.1.4:3773",
            "http://mc.example",
            "http://127.0.0.1:3773",
            "https://127.0.0.1:8443",
            "https://[::1]:8443",
            "https://[::ffff:127.0.0.1]:8443",
            "https://localhost:8443",
            "not a url",
        ] {
            assert!(direct_route(direct), "{direct}");
        }
        for proxied in [
            "https://mc.example",
            "https://192.168.1.4:8443",
            "https://[::ffff:192.168.1.4]:8443",
        ] {
            assert!(!direct_route(proxied), "{proxied}");
        }
    }

    #[test]
    fn a_link_names_its_origin_and_token() {
        let link = read_link("http://192.168.1.4:3773/pair#token=abc%20").unwrap();
        assert_eq!(link.origins, ["http://192.168.1.4:3773"]);
        assert_eq!(link.token, "abc");
        let link = read_link("  https://mc.example/pair?token=q ").unwrap();
        assert_eq!(link.origins, ["https://mc.example"]);
        assert_eq!(link.token, "q");
    }

    #[test]
    fn a_link_without_a_scheme_tries_https_then_http() {
        let link = read_link("//laptop.local:3773/pair#token=t").unwrap();
        assert_eq!(
            link.origins,
            ["https://laptop.local:3773", "http://laptop.local:3773"]
        );
    }

    #[test]
    fn a_machine_that_takes_the_greeting_and_says_nothing_is_not_asked_in_the_clear() {
        // Something listens and has not said it speaks no HTTPS.
        let machine = crate::tls_mc::Machine::start(crate::tls_mc::Greeted::Silent);
        let link = read_link(&format!("{}/pair#token=t", machine.address())).unwrap();
        let result = exchange_within(Duration::from_secs(1), &link, &Client::default());
        assert_eq!(result.outcome, Outcome::Unreachable);
        assert_eq!(result.origin, link.origins[0]);
        assert_eq!(machine.heard().plain, Vec::<String>::new());
    }

    #[test]
    fn a_link_needs_a_host_a_token_and_http() {
        assert_eq!(read_link("http://mc.example/pair"), None);
        assert_eq!(read_link("ftp://mc.example/pair#token=t"), None);
        assert_eq!(read_link("#token=t"), None);
        assert_eq!(read_link("http://mc.example/pair#token=%20"), None);
    }

    #[test]
    fn an_invitation_is_a_full_link_or_the_apps_link_to_one() {
        let full = "http://10.0.0.2:3773/pair#token=t";
        assert_eq!(
            read_invitation(full),
            Some(Invitation {
                link: full.into(),
                address: "http://10.0.0.2:3773".into()
            })
        );
        let app = "hal-c2://pair?pairingUrl=http%3A%2F%2F10.0.0.2%3A3773%2Fpair%23token%3Dt";
        assert_eq!(read_invitation(app).unwrap().link, full);
        let unicode = read_invitation("https://bücher.example/pair#token=t").unwrap();
        assert_eq!(unicode.address, "https://xn--bcher-kva.example");
    }

    #[test]
    fn a_port_typed_without_a_scheme_stays_on_both_origins() {
        let link = read_link("10.0.0.2:443/pair#token=t").unwrap();
        assert_eq!(link.origins, ["https://10.0.0.2", "http://10.0.0.2:443"]);
        let link = read_link("10.0.0.2:80/pair#token=t").unwrap();
        assert_eq!(link.origins, ["https://10.0.0.2:80", "http://10.0.0.2"]);
    }

    #[test]
    fn an_invitation_guesses_nothing() {
        for text in [
            "10.0.0.2:3773/pair#token=t",
            "http://user@10.0.0.2/pair#token=t",
            "hal-c2://pair?pairingUrl=a&pairingUrl=b",
            "hal-c2://pair/x?pairingUrl=http%3A%2F%2Fh%2F%23token%3Dt",
            "hal-c2://pair?pairingUrl=hal-c2%3A%2F%2Fpair",
            "hal-c2://other?pairingUrl=http%3A%2F%2Fh%2F%23token%3Dt",
        ] {
            assert_eq!(read_invitation(text), None, "{text}");
        }
        let long = format!("http://h/pair#token={}", "t".repeat(LONGEST_INVITATION));
        assert_eq!(read_invitation(&long), None);
    }

    fn wrapped(link: &str) -> String {
        let mut query = url::form_urlencoded::Serializer::new(String::new());
        query.append_pair("pairingUrl", link);
        format!("hal-c2://pair?{}", query.finish())
    }

    /// A pairing link of exactly `size` UTF-16 units.
    fn link_of_exactly(size: usize, padding: char) -> String {
        let head = "https://mc.example.test/pair?p=";
        let tail = "#token=abc";
        let fill = (size - head.len() - tail.len()) / padding.len_utf16();
        format!("{head}{}{tail}", padding.to_string().repeat(fill))
    }

    /// Both read, the plain link and the app's link carrying it.
    fn reads_both_ways(link: &str) {
        let plain = read_invitation(link).expect("plain");
        assert_eq!(plain.link, link);
        let carried = read_invitation(&wrapped(link)).expect("wrapped");
        assert_eq!(carried, plain);
    }

    #[test]
    fn the_cap_is_on_the_link_not_on_the_app_link_that_wraps_it() {
        let mut link = String::from("https://mc.example.test:8443/pair?");
        while link.len() < 1500 {
            link.push_str("&a=b");
        }
        link.push_str("#token=abc");
        assert!(wrapped(&link).len() > LONGEST_INVITATION);
        reads_both_ways(&link);
    }

    #[test]
    fn wide_characters_and_surrogate_pairs_are_read_wrapped_too() {
        // Three UTF-8 bytes a unit: some 7,300 characters wrapped.
        let wide = format!(
            "https://mc.example.test/pair?padding={}#token=abc",
            "\u{754C}".repeat(800)
        );
        assert!(wrapped(&wide).len() > 3 * LONGEST_INVITATION + 64);
        reads_both_ways(&wide);
        // Both caps meet: a link at the cap wraps to some 18,000 characters.
        let at_cap = link_of_exactly(LONGEST_INVITATION, '\u{754C}');
        assert_eq!(units(&at_cap), LONGEST_INVITATION);
        assert!(wrapped(&at_cap).len() > 8 * LONGEST_INVITATION);
        reads_both_ways(&at_cap);
        // Two units and twelve characters encoded each.
        let pairs = format!(
            "https://mc.example.test/pair?padding={}#token=abc",
            "\u{1F600}".repeat(1000)
        );
        assert!(units(&pairs) > 2000 && units(&pairs) <= LONGEST_INVITATION);
        reads_both_ways(&pairs);
    }

    #[test]
    fn the_caps_are_exact() {
        let at_cap = link_of_exactly(LONGEST_INVITATION, 'a');
        assert_eq!(units(&at_cap), LONGEST_INVITATION);
        reads_both_ways(&at_cap);
        let over = link_of_exactly(LONGEST_INVITATION + 1, 'a');
        assert_eq!(read_invitation(&over), None);
        assert_eq!(read_invitation(&wrapped(&over)), None);

        // The wrapper's cap: padding is a query item beside the carried link,
        // which stays within its cap, so only the wrapper's cap tells them apart.
        let head = format!("{}&pad=", wrapped(&link_of_exactly(1500, 'a')));
        assert!(head.len() < LONGEST_WRAPPED_INVITATION);
        let at_wrapper_cap = format!(
            "{head}{}",
            "a".repeat(LONGEST_WRAPPED_INVITATION - head.len())
        );
        assert_eq!(at_wrapper_cap.len(), LONGEST_WRAPPED_INVITATION);
        assert!(read_invitation(&at_wrapper_cap).is_some());
        assert_eq!(read_invitation(&format!("{at_wrapper_cap}a")), None);
    }

    #[test]
    fn a_wrapped_link_over_the_cap_is_turned_away_whatever_wraps_it() {
        let link = link_of_exactly(2100, 'a');
        assert_eq!(read_invitation(&link), None);
        assert_eq!(read_invitation(&wrapped(&link)), None);
        let short = wrapped(&link_of_exactly(1500, 'a'));
        assert!(read_invitation(&short).is_some());
        assert_eq!(
            read_invitation(&format!("{short}&pad={}", "a".repeat(20_000))),
            None
        );
    }
}
