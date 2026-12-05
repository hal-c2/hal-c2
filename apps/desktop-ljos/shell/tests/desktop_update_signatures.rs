//! The desktop app's updates are signed releases: which asset a release
//! offers this machine, the trusted key, the Apple team check, and staging,
//! where only bytes the release key signed, whole and within the caps,
//! ever reach the staged path, however they arrive.

#[path = "support/minisign.rs"]
mod minisign;

use std::io::Read;
use std::path::Path;

use hal_c2_shell::controllers::desktop_update::stage;
use hal_c2_shell::desktop_update::{self as logic, Release};
use minisign::TestKey;
use proptest::prelude::*;
use serde_json::json;
use sha2::Digest as _;

const FILE: &str = "hal-c2-ljos-1.4.0-linux-x64.AppImage";

const PLACEHOLDER: &str = "untrusted comment: PLACEHOLDER: no release key yet, see docs/operations/release.md\nPLACEHOLDER\n";

fn sha256(bytes: &[u8]) -> String {
    logic::digest_hex(&sha2::Sha256::new_with_prefix(bytes))
}

fn release(size: i64, sha256: String) -> Release {
    Release {
        version: "1.4.0".into(),
        asset: "https://example/hal-c2-ljos-1.4.0-linux-x64.AppImage".into(),
        file: "hal-c2-ljos-1.4.0-linux-x64.AppImage".into(),
        signature: "https://example/hal-c2-ljos-1.4.0-linux-x64.AppImage.minisig".into(),
        size,
        sha256,
        ..Release::default()
    }
}

/// A body handed out at most `chunk` bytes per read.
struct Chunked {
    data: Vec<u8>,
    at: usize,
    chunk: usize,
}

impl Read for Chunked {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        let count = self.chunk.min(buf.len()).min(self.data.len() - self.at);
        buf[..count].copy_from_slice(&self.data[self.at..self.at + count]);
        self.at += count;
        Ok(count)
    }
}

type Body = Result<(Box<dyn Read + Send>, Option<u64>), String>;

fn body(data: Vec<u8>, chunk: usize, length: bool) -> Body {
    let length = length.then_some(data.len() as u64);
    Ok((Box::new(Chunked { data, at: 0, chunk }), length))
}

fn staged(dir: &Path) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(dir)
        .map(|entries| {
            entries
                .flatten()
                .map(|entry| entry.file_name().to_string_lossy().into_owned())
                .collect()
        })
        .unwrap_or_default();
    names.sort();
    names
}

#[test]
fn the_placeholder_key_is_no_key() {
    assert!(logic::trusted_key(PLACEHOLDER).is_none());
    assert!(logic::trusted_key("untrusted comment: x\nnot base64!\n").is_none());
    assert!(logic::trusted_key("").is_none());
    let key = logic::trusted_key(&TestKey::new(7).pub_file()).expect("a key");
    let signed = TestKey::new(7).sign(b"bytes", "x");
    let signature = minisign_verify::Signature::decode(&signed).expect("a signature");
    assert!(key.verify(b"bytes", &signature, false).is_ok());
    // The checked-in key: refused until the maintainer replaces it.
    if logic::RELEASE_KEY.lines().nth(1) == Some("PLACEHOLDER") {
        assert!(logic::trusted_key(logic::RELEASE_KEY).is_none());
    }
}

#[test]
fn a_build_that_cannot_verify_refuses_updates_and_says_why() {
    assert!(logic::signing_refusal(false, "linux", "").contains("no release signing key"));
    assert!(logic::signing_refusal(true, "macos", " ").contains("Apple team"));
    assert_eq!(logic::signing_refusal(true, "macos", "ABCDE12345"), "");
    assert_eq!(logic::signing_refusal(true, "linux", ""), "");
    let environment = logic::Environment {
        platform: "linux".into(),
        app_image: "/opt/x.AppImage".into(),
        packaged: true,
        feed_url: "https://example/releases".into(),
        signing_refusal: logic::signing_refusal(false, "linux", ""),
        ..logic::Environment::default()
    };
    assert!(!logic::enabled_for(&environment));
    assert_eq!(
        logic::disabled_reason(&environment),
        environment.signing_refusal
    );
}

/// The app is the release it was installed from: it reports the release's
/// version (HAL_C2_VERSION, not the crate's), so once it runs 1.4.0 the feed's
/// 1.4.0 is no longer offered, and only a newer release is.
#[test]
fn the_installed_release_is_not_offered_again() {
    let environment = logic::Environment::system();
    assert_eq!(environment.app_version, hal_c2_shell::APP_VERSION);
    let at = |version: &str| Release {
        version: version.into(),
        ..release(1, String::new())
    };
    // Stable fixtures: this build's own version may be a prerelease, which
    // the stable channel skips whatever the comparison says.
    assert!(logic::select(&[at("1.4.0")], "1.4.0", logic::STABLE, false).is_none());
    let offer = logic::select(&[at("1.4.0"), at("1.4.1")], "1.4.0", logic::STABLE, false);
    assert_eq!(offer.map(|o| o.release.version), Some("1.4.1".to_owned()));
}

/// Rust names the architectures `x86_64` and `aarch64`; the assets `x64` and
/// `arm64`. An ARM64 build finds its own asset.
#[test]
fn an_arm64_build_finds_its_asset() {
    assert_eq!(logic::arch_name("x86_64"), "x64");
    assert_eq!(logic::arch_name("aarch64"), "arm64");
    assert_eq!(
        logic::asset_name("1.4.0", "linux", logic::arch_name("aarch64")).as_deref(),
        Some("hal-c2-ljos-1.4.0-linux-arm64.AppImage")
    );
    assert_eq!(
        logic::asset_name("1.4.0", "macos", logic::arch_name("aarch64")).as_deref(),
        Some("hal-c2-ljos-1.4.0-macos-arm64.zip")
    );
}

#[test]
fn asset_names_follow_the_release_contract() {
    let name = |platform, arch| logic::asset_name("1.4.0-rc.1", platform, arch);
    assert_eq!(
        name("linux", "x64").as_deref(),
        Some("hal-c2-ljos-1.4.0-rc.1-linux-x64.AppImage")
    );
    assert_eq!(
        name("linux", "arm64").as_deref(),
        Some("hal-c2-ljos-1.4.0-rc.1-linux-arm64.AppImage")
    );
    assert_eq!(
        name("macos", "arm64").as_deref(),
        Some("hal-c2-ljos-1.4.0-rc.1-macos-arm64.zip")
    );
    assert_eq!(name("macos", "x64"), None);
    assert_eq!(
        name("windows", "arm64").as_deref(),
        Some("hal-c2-ljos-1.4.0-rc.1-windows-arm64.zip")
    );
    assert_eq!(name("linux", "riscv64"), None);
    assert_eq!(name("mobile", "arm64"), None);
}

fn asset(name: &str, scheme: &str) -> serde_json::Value {
    json!({"name": name, "browser_download_url": format!("{scheme}://example/{name}"), "size": 10})
}

#[test]
fn the_feed_offers_this_machines_signed_build() {
    let a = "hal-c2-ljos-1.4.0-linux-x64.AppImage";
    let feed = json!([
        {"tag_name": "v1.4.0", "assets": [
            asset("hal-c2-ljos-1.4.0-linux-arm64.AppImage", "https"),
            asset("hal-c2-ljos-1.4.0-linux-arm64.AppImage.minisig", "https"),
            asset("HAL-C2-x86_64.AppImage", "https"),
            asset(a, "https"),
            asset(&format!("{a}.minisig"), "https"),
        ]},
        // No signature beside it.
        {"tag_name": "v1.5.0", "assets": [asset("hal-c2-ljos-1.5.0-linux-x64.AppImage", "https")]},
        // A signature that is not https.
        {"tag_name": "v1.6.0", "assets": [
            asset("hal-c2-ljos-1.6.0-linux-x64.AppImage", "https"),
            asset("hal-c2-ljos-1.6.0-linux-x64.AppImage.minisig", "http"),
        ]},
        // Not a v<version> tag.
        {"tag_name": "mc-v1.7.0", "assets": [
            asset("hal-c2-ljos-1.7.0-linux-x64.AppImage", "https"),
            asset("hal-c2-ljos-1.7.0-linux-x64.AppImage.minisig", "https"),
        ]},
        // Over the cap.
        {"tag_name": "v1.8.0", "assets": [
            {"name": "hal-c2-ljos-1.8.0-linux-x64.AppImage", "size": 2_000_000_000_i64,
             "browser_download_url": "https://example/hal-c2-ljos-1.8.0-linux-x64.AppImage"},
            asset("hal-c2-ljos-1.8.0-linux-x64.AppImage.minisig", "https"),
        ]},
    ]);
    let bytes = serde_json::to_vec(&feed).unwrap();
    let releases = logic::parse_feed(&bytes, "linux", "x64");
    assert_eq!(releases.len(), 1, "{releases:?}");
    let chosen = &releases[0];
    assert_eq!(chosen.version, "1.4.0");
    assert_eq!(chosen.file, a);
    assert_eq!(chosen.asset, format!("https://example/{a}"));
    assert_eq!(chosen.signature, format!("https://example/{a}.minisig"));
    // No digest is fine: the signature is what is trusted.
    assert_eq!(chosen.sha256, "");

    assert_eq!(logic::parse_feed(&bytes, "linux", "arm64").len(), 1);
    assert!(logic::parse_feed(&bytes, "macos", "arm64").is_empty());
}

#[test]
fn the_apple_team_must_be_the_builds() {
    let shown = "Executable=/x\nIdentifier=ai.hal-c2.desktop\nTeamIdentifier=ABCDE12345\n";
    assert_eq!(logic::team_id_of(shown), Some("ABCDE12345"));
    assert_eq!(logic::team_id_of("TeamIdentifier=not set\n"), None);
    assert!(logic::check_team(shown, "ABCDE12345").is_ok());
    assert!(logic::check_team(shown, "ZZZZZ99999").is_err());
    assert!(logic::check_team("Signature=adhoc\n", "ABCDE12345").is_err());
    assert!(logic::check_team(shown, "").is_err());
}

#[test]
fn a_signed_download_is_staged_with_its_signature() {
    let key = TestKey::new(1);
    let payload = b"an AppImage".to_vec();
    let signature = key.sign(&payload, FILE);
    let dir = tempfile::tempdir().unwrap();
    let target = dir.path().join("1.4.0");
    stage(
        &release(payload.len() as i64, sha256(&payload)),
        Some(&key.public()),
        (signature.as_bytes(), None),
        || body(payload.clone(), 3, true),
        &target,
        1024,
        &|_| {},
    )
    .unwrap();
    let file = target.join("hal-c2-ljos-1.4.0-linux-x64.AppImage");
    assert_eq!(std::fs::read(&file).unwrap(), payload);
    let mut minisig = file.as_os_str().to_owned();
    minisig.push(".minisig");
    let minisig = std::fs::read(&minisig).unwrap();
    assert_eq!(minisig, signature.as_bytes());
    // What the install checks again before it runs the file.
    logic::verify_file(Some(&key.public()), &minisig, &file, "1.4.0", FILE).unwrap();
    // Installing it as another version: its signature names this one.
    let newer = "hal-c2-ljos-1.5.0-linux-x64.AppImage";
    assert!(logic::verify_file(Some(&key.public()), &minisig, &file, "1.5.0", newer).is_err());
    std::fs::write(&file, b"an AppImage, changed").unwrap();
    assert!(logic::verify_file(Some(&key.public()), &minisig, &file, "1.4.0", FILE).is_err());
}

#[test]
fn a_signature_must_name_the_asset_of_the_version_installed() {
    let key = TestKey::new(1);
    let payload = b"an older AppImage".to_vec();
    let stage_with = |signature: String| {
        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("1.4.0");
        let result = stage(
            &release(payload.len() as i64, String::new()),
            Some(&key.public()),
            (signature.as_bytes(), None),
            || body(payload.clone(), 7, true),
            &target,
            1024,
            &|_| {},
        );
        (result, staged(&target))
    };
    // A genuinely signed older release served under 1.4.0's name.
    let (result, files) = stage_with(key.sign(&payload, "hal-c2-ljos-1.3.0-linux-x64.AppImage"));
    assert!(result.unwrap_err().contains("signed as hal-c2-ljos-1.3.0"));
    assert!(files.is_empty());
    // No file: field at all.
    let (result, files) = stage_with(key.sign_with(&payload, "timestamp:1", true));
    assert!(result.unwrap_err().contains("does not name its file"));
    assert!(files.is_empty());
    // Unknown fields beside it are ignored.
    let (result, _) =
        stage_with(key.sign_with(&payload, &format!("timestamp:1\tfile:{FILE}\thashed"), true));
    result.unwrap();
    let (result, files) = stage_with(key.sign(&payload, FILE));
    result.unwrap();
    assert_eq!(files, vec![FILE.to_owned(), format!("{FILE}.minisig")]);
}

/// A body that must not be read.
struct Untouched;

impl Read for Untouched {
    fn read(&mut self, _: &mut [u8]) -> std::io::Result<usize> {
        panic!("the asset was read")
    }
}

#[test]
fn an_oversized_download_is_refused_before_it_is_read() {
    let key = TestKey::new(1);
    let dir = tempfile::tempdir().unwrap();
    let result = stage(
        &release(0, String::new()),
        Some(&key.public()),
        (key.sign(b"x", FILE).as_bytes(), None),
        || Ok((Box::new(Untouched), Some(2048))),
        dir.path(),
        1024,
        &|_| {},
    );
    assert!(result.unwrap_err().contains("too large"));
    let result = stage(
        &release(0, String::new()),
        Some(&key.public()),
        (&[b'x'; 5000][..], None),
        || panic!("the asset was fetched"),
        dir.path(),
        1024,
        &|_| {},
    );
    assert!(result.unwrap_err().contains("signature is too large"));
}

#[derive(Clone, Copy, Debug)]
enum Signer {
    Trusted,
    OtherKey,
    /// The trusted key over the bytes themselves (minisign's legacy kind).
    Legacy,
    /// The trusted key's signature with its trusted comment changed.
    EditedComment,
    /// The trusted key's signature of another version's asset.
    OtherFile,
    /// The trusted key's signature naming no file.
    NoFile,
    Garbage,
    Missing,
}

#[derive(Clone, Copy, Debug)]
enum Tamper {
    None,
    Flip(usize),
    Truncate(usize),
    Append(u8),
}

#[derive(Clone, Copy, Debug)]
enum Digest {
    Absent,
    Right,
    Wrong,
}

fn signer() -> impl Strategy<Value = Signer> {
    prop_oneof![
        3 => Just(Signer::Trusted),
        1 => Just(Signer::OtherKey),
        1 => Just(Signer::Legacy),
        1 => Just(Signer::EditedComment),
        1 => Just(Signer::OtherFile),
        1 => Just(Signer::NoFile),
        1 => Just(Signer::Garbage),
        1 => Just(Signer::Missing),
    ]
}

fn tamper() -> impl Strategy<Value = Tamper> {
    prop_oneof![
        3 => Just(Tamper::None),
        1 => any::<usize>().prop_map(Tamper::Flip),
        1 => (1usize..64).prop_map(Tamper::Truncate),
        1 => any::<u8>().prop_map(Tamper::Append),
    ]
}

fn digest() -> impl Strategy<Value = Digest> {
    prop_oneof![
        Just(Digest::Absent),
        Just(Digest::Right),
        Just(Digest::Wrong)
    ]
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(256))]

    /// However the bytes arrive, the staged path holds exactly the signed
    /// release or nothing: a missing, foreign, legacy or edited signature,
    /// one for another version's asset or naming none,
    /// changed bytes, a wrong digest, a missing key or a body over the cap
    /// never reach it, and no partial file is left behind.
    #[test]
    fn only_signed_bytes_are_staged(
        payload in prop::collection::vec(any::<u8>(), 0..2048),
        signer in signer(),
        tamper in tamper(),
        digest in digest(),
        has_key in prop::bool::weighted(0.85),
        declared in any::<bool>(),
        length_header in any::<bool>(),
        chunk in 1usize..700,
        slack in -3i64..3,
    ) {
        let trusted = TestKey::new(1);
        let other = TestKey::new(2);
        let signature = match signer {
            Signer::Trusted => trusted.sign(&payload, FILE),
            Signer::OtherKey => other.sign(&payload, FILE),
            Signer::Legacy => trusted.sign_with(&payload, &format!("timestamp:1\tfile:{FILE}"), false),
            Signer::EditedComment => trusted
                .sign(&payload, FILE)
                .replace("timestamp:1", "timestamp:2"),
            Signer::OtherFile => trusted.sign(&payload, "hal-c2-ljos-1.3.0-linux-x64.AppImage"),
            Signer::NoFile => trusted.sign_with(&payload, "timestamp:1", true),
            Signer::Garbage => "untrusted comment: x\nnot a signature\n".into(),
            Signer::Missing => String::new(),
        };
        let mut delivered = payload.clone();
        match tamper {
            Tamper::None => {}
            Tamper::Flip(at) => {
                if !delivered.is_empty() {
                    let at = at % delivered.len();
                    delivered[at] ^= 0x01;
                }
            }
            Tamper::Truncate(count) => {
                delivered.truncate(delivered.len().saturating_sub(count));
            }
            Tamper::Append(byte) => delivered.push(byte),
        }
        let sha = match digest {
            Digest::Absent => String::new(),
            Digest::Right => sha256(&payload),
            Digest::Wrong => sha256(b"something else"),
        };
        let size = if declared { payload.len() as i64 } else { 0 };
        let cap = (payload.len() as i64 + slack).max(0) as u64;
        let key = trusted.public();
        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("1.4.0");
        let result = stage(
            &release(size, sha),
            has_key.then_some(&key),
            (signature.as_bytes(), None),
            || body(delivered.clone(), chunk, length_header),
            &target,
            cap,
            &|percent| assert!((0..=100).contains(&percent)),
        );
        let accepts = has_key
            && matches!(signer, Signer::Trusted)
            && delivered == payload
            && !matches!(digest, Digest::Wrong)
            && payload.len() as u64 <= cap;
        prop_assert_eq!(result.is_ok(), accepts, "{:?}", result);
        let file = "hal-c2-ljos-1.4.0-linux-x64.AppImage";
        if accepts {
            prop_assert_eq!(staged(&target), vec![file.to_owned(), format!("{file}.minisig")]);
            prop_assert_eq!(std::fs::read(target.join(file)).unwrap(), payload);
        } else {
            prop_assert_eq!(staged(&target), Vec::<String>::new());
        }
    }
}
