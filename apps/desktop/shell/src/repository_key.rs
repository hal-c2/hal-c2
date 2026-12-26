//! One name for a repository however its address is written, by the MC's rule
//! (`HalC2.RepositoryKey`): `host/owner/.../name`, lowercase, escaped one way.
//!
//! The keys are for comparing. What a user reads, what opens in a browser and
//! what the MC is asked for keeps the spelling of the address ([`parts`]).
//! `apps/server-ex/test/fixtures/repository_keys.json` holds this and the MC
//! to the same answers.

use std::fmt::Write;
use std::net::Ipv6Addr;
use std::sync::LazyLock;

use regex::Regex;

use crate::bridge::percent_decode_bytes;

/// Azure DevOps' ssh hosts: their server decodes the path of ssh's own form.
const AZURE_SSH: [&str; 2] = ["ssh.dev.azure.com", "vs-ssh.visualstudio.com"];

/// `address` as `host/owner/repo`; one without a host and two path segments
/// only trimmed.
pub fn of(address: &str) -> String {
    if let Some((host, path)) = parse(address, true) {
        return format!("{host}/{path}");
    }
    let trimmed = address.trim().trim_end_matches('/');
    let bare = match trimmed.char_indices().nth_back(3) {
        Some((at, _)) if trimmed[at..].eq_ignore_ascii_case(".git") => &trimmed[..at],
        _ => trimmed,
    };
    lowercase(bare)
}

/// The host and the path of `address`, the path as it is written there.
pub fn parts(address: &str) -> Option<(String, String)> {
    parse(address, false)
}

/// A repository path in the one spelling keys use: lowercase, escaped only
/// where it must be.
pub fn path(path: &str) -> String {
    let segments: Vec<String> = path
        .split('/')
        .map(|s| spell(&percent_decode_bytes(s)))
        .collect();
    segments.join("/")
}

/// `host` without its port; an IPv6 address without its brackets, whose colons
/// start no port.
pub fn host_name(host: &str) -> &str {
    if let Some(rest) = host.strip_prefix('[') {
        return rest.split(']').next().unwrap_or(rest);
    }
    match host.split_once(':') {
        Some((name, port)) if !port.contains(':') => name,
        _ => host,
    }
}

/// `keyed` decodes a URL's escapes and spells the path as keys do; the path
/// is as written otherwise.
fn parse(address: &str, keyed: bool) -> Option<(String, String)> {
    let (url, host, path) = split(address.trim())?;
    let mut host = host_of(host);
    let decode = keyed && (url || AZURE_SSH.contains(&host.as_str()));
    let mut segments: Vec<Vec<u8>> = path
        .split('/')
        .filter(|s| !s.is_empty())
        .map(|s| {
            if decode {
                percent_decode_bytes(s)
            } else {
                s.into()
            }
        })
        .collect();
    if segments.len() < 2 {
        return None;
    }
    // Azure DevOps names one repository differently over ssh.
    if segments.len() == 4 && segments[0].eq_ignore_ascii_case(b"v3") {
        if host == AZURE_SSH[0] {
            segments.remove(0);
            segments.insert(2, b"_git".to_vec());
            host = "dev.azure.com".into();
        } else if host == AZURE_SSH[1] {
            segments.remove(0);
            host = format!("{}.visualstudio.com", spell(&segments.remove(0)));
            segments.insert(1, b"_git".to_vec());
        }
    }
    // One `.git` at the end is no part of the name, except right under Azure
    // DevOps' `_git`.
    if let [.., owner, name] = segments.as_mut_slice()
        && !owner.eq_ignore_ascii_case(b"_git")
        && let Some((bare @ [_, ..], suffix)) = name.split_last_chunk::<4>()
        && suffix.eq_ignore_ascii_case(b".git")
    {
        let length = bare.len();
        name.truncate(length);
    }
    let written: Vec<String> = segments
        .iter()
        .map(|s| {
            if keyed {
                spell(s)
            } else {
                String::from_utf8_lossy(s).into_owned()
            }
        })
        .collect();
    Some((host, written.join("/")))
}

/// Whether `address` is a URL, its host and its path: a `ssh`, `http(s)` or
/// `git` URL, else ssh's own form.
fn split(address: &str) -> Option<(bool, &str, &str)> {
    static URL: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(
            r"(?i)\A(?:ssh|https?|git)://(?:[^/?#]*@)?(\[[^\]/]*\]|[^/?#:]+)(?::[0-9]*)?(/[^?#]*)",
        )
        .expect("a valid pattern")
    });
    // An IPv6 address, or a host and port, in brackets.
    static BRACKETED: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"\A(?:[^/@:\s]+@)?(\[[^\]/]+\]):(.+)\z").expect("a valid pattern")
    });
    static SSH: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"\A(?:[^/@:\s]+@)?([^/@:\\\s]{2,}):(.+)\z").expect("a valid pattern")
    });
    let found = |pattern: &Regex| {
        let found = pattern.captures(address)?;
        Some((found.get(1)?.as_str(), found.get(2)?.as_str()))
    };
    if let Some((host, path)) = found(&URL) {
        return Some((true, host, path));
    }
    // Not a URL of another scheme, nor a remote helper (`helper::address`).
    let ssh = |(_, path): &(&str, &str)| !path.starts_with(':') && !path.starts_with("//");
    let (host, path) = found(&BRACKETED).or_else(|| found(&SSH).filter(ssh))?;
    Some((false, host, path))
}

/// An IPv6 address loses its brackets and is written the short way.
fn host_of(host: &str) -> String {
    let Some(inner) = host.strip_prefix('[') else {
        return lowercase(host);
    };
    let inner = inner.trim_end_matches(']');
    let inner = inner.rsplit('@').next().unwrap_or(inner);
    if let Ok(ip) = inner.parse::<Ipv6Addr>() {
        return ip.to_string();
    }
    lowercase(match inner.rsplit_once(':') {
        Some((name, port)) if !port.is_empty() && port.bytes().all(|b| b.is_ascii_digit()) => name,
        _ => inner,
    })
}

/// Lowercase, and escaped as a browser writes it in a path. A dot segment is
/// escaped, so no key holds a `..`.
fn spell(segment: &[u8]) -> String {
    let mut lower = Vec::with_capacity(segment.len());
    for chunk in segment.utf8_chunks() {
        lower.extend_from_slice(lowercase(chunk.valid()).as_bytes());
        lower.extend_from_slice(chunk.invalid());
    }
    if matches!(lower.as_slice(), b"." | b"..") {
        return "%2e".repeat(lower.len());
    }
    let mut out = String::with_capacity(lower.len());
    for byte in lower {
        if byte.is_ascii_alphanumeric() || b"-._~!$&'()*+,;=:@".contains(&byte) {
            out.push(byte.into());
        } else {
            let _ = write!(out, "%{byte:02x}");
        }
    }
    out
}

/// By character, as the MC does: `str::to_lowercase` writes a last Σ as ς.
fn lowercase(text: &str) -> String {
    text.chars().flat_map(char::to_lowercase).collect()
}

#[cfg(test)]
mod tests {
    use serde_json::Value;

    use super::{host_name, of, parts, path};

    /// The addresses the MC's own tests read (repository_key_test.exs).
    fn table() -> Value {
        let file = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../server-ex/test/fixtures/repository_keys.json"
        );
        serde_json::from_str(&std::fs::read_to_string(file).expect(file)).expect("valid JSON")
    }

    fn cases(name: &str) -> Vec<Value> {
        let cases = table()[name].as_array().cloned().unwrap_or_default();
        assert!(!cases.is_empty(), "{name}");
        cases
    }

    #[test]
    fn it_names_every_address_as_the_mc_does() {
        for case in cases("same") {
            for address in case["addresses"].as_array().expect("addresses") {
                let address = address.as_str().expect("an address");
                assert_eq!(of(address), case["key"], "{}: {address:?}", case["why"]);
            }
        }
    }

    #[test]
    fn a_path_has_one_spelling_and_keeps_it() {
        for case in cases("paths") {
            let written = case["path"].as_str().expect("a path");
            assert_eq!(path(written), case["key"], "{written}");
            assert_eq!(path(&path(written)), case["key"], "{written} twice");
        }
    }

    #[test]
    fn the_parts_are_as_written() {
        for case in cases("parts") {
            let address = case["address"].as_str().expect("an address");
            let want = case["host"].as_str().zip(case["path"].as_str());
            let read = parts(address);
            let read = read.as_ref().map(|(h, p)| (h.as_str(), p.as_str()));
            assert_eq!(read, want, "{address}");
        }
    }

    #[test]
    fn a_hosts_name_has_no_port() {
        for (host, name) in [
            ("git.local", "git.local"),
            ("git.local:3000", "git.local"),
            ("2001:db8::1", "2001:db8::1"),
            ("[2001:db8::1]", "2001:db8::1"),
            ("[2001:db8::1]:3000", "2001:db8::1"),
        ] {
            assert_eq!(host_name(host), name, "{host}");
        }
    }
}
