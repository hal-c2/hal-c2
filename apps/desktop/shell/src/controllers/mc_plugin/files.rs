//! The files a plugin's clients load, as one machine served them.
//!
//! What a machine says of its files (its plugin's revision) decides nothing:
//! a set of files is known by the [`digest`] made here of what came, and is
//! kept under it (`<cache>/<digest>/<plugin>/<path>`), so machines share a
//! copy only when they served the same bytes, and nothing one serves lands
//! where another's is read. Files on disk are only what QML loads, never
//! instead of asking the machine.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::time::Duration;

use serde_json::json;
use sha2::{Digest as _, Sha256};
use url::Url;

use super::{contributes, running, text};
use crate::json::Json;

/// How long a digest's directory outlives its last use: the files are fetched
/// again at every start, so this only spares another window's.
const UNUSED: Duration = Duration::from_secs(30 * 24 * 60 * 60);

/// What a set of files was fetched for; another one is fetched anew.
#[derive(Clone, Default, PartialEq)]
pub(super) struct Want {
    pub revision: String,
    pub runs: bool,
    roles: String,
}

impl Want {
    pub fn of(entry: &Json) -> Self {
        Want {
            revision: text(entry, "revision").to_owned(),
            runs: running(entry),
            roles: roles(entry),
        }
    }
}

/// A plugin's files on one machine: on their way, and then kept.
#[derive(Default)]
pub(super) struct Files {
    /// Which fetch this is: an answer to an earlier one is not its.
    pub ask: u64,
    pub want: Want,
    pub pending: HashSet<String>,
    /// Path → what came, or why nothing did; empty once kept.
    fetched: BTreeMap<String, Result<Vec<u8>, String>>,
    /// A file came of another revision: the set is never whole, and the next
    /// listing asks for it again.
    mixed: bool,
    /// The machine's pages were open, or on their way to replace ones that
    /// were: theirs stay a tab of their own while these come.
    pub replaces: bool,
    /// The whole set, once every file has come or failed; while the same is
    /// fetched anew, what the machine served before.
    pub kept: Option<Kept>,
    /// The digest kept before this fetch, to remove once another replaces it.
    pub before: Option<String>,
}

/// A whole set of files.
#[derive(Clone, Default)]
pub(super) struct Kept {
    pub digest: String,
    /// Path → local file URL.
    pub urls: HashMap<String, String>,
    /// Path → why it could not be fetched.
    pub errors: BTreeMap<String, String>,
}

impl Files {
    /// The files `entry` names, to be asked for as `ask` instead of `old`.
    pub fn new(ask: u64, want: Want, entry: &Json, old: Option<Files>) -> Self {
        let old = old.unwrap_or_default();
        Files {
            ask,
            pending: files_of(entry).into_iter().collect(),
            replaces: old.want.runs && (old.replaces || old.kept.is_some()),
            before: old.kept.as_ref().map(|it| it.digest.clone()).or(old.before),
            // Asked again only in case they have changed: an open page stays
            // until it is known that they have.
            kept: old
                .kept
                .filter(|kept| old.want == want && kept.errors.is_empty()),
            want,
            ..Files::default()
        }
    }

    /// Whether the set can no longer become whole.
    pub fn stuck(&self) -> bool {
        self.pending.is_empty() && self.mixed
    }

    /// Takes `plugins.file`'s answer for `path`; whether it was the last.
    pub fn take(&mut self, path: &str, answer: Result<Json, String>) -> bool {
        if !self.pending.remove(path) {
            return false;
        }
        let came = match answer {
            // Another version answered: its own listing brings it.
            Ok(file) if text(&file, "revision") != self.want.revision => {
                self.mixed = true;
                return false;
            }
            Ok(file) => bytes(&file).ok_or_else(|| format!("{path} did not come whole")),
            Err(error) => Err(error),
        };
        self.fetched.insert(path.to_owned(), came);
        self.pending.is_empty() && !self.mixed
    }

    /// Keeps the whole set under `root`.
    pub fn keep(&mut self, root: &Path, id: &str) {
        let fetched = std::mem::take(&mut self.fetched);
        let digest = digest(&self.want.roles, &fetched);
        let mut kept = Kept::default();
        let dir = root.join(&digest);
        for (path, came) in fetched {
            let local = local_path(&dir, id, &path);
            match came.and_then(|bytes| {
                write(&local, &bytes).map_err(|error| format!("{path} could not be kept: {error}"))
            }) {
                Ok(()) => {
                    kept.urls.insert(path, file_url(&local));
                }
                Err(error) => {
                    kept.errors.insert(path, error);
                }
            }
        }
        if !kept.urls.is_empty() {
            let _ = std::fs::write(dir.join(USED), "");
        }
        kept.digest = digest;
        self.kept = Some(kept);
    }
}

/// The file whose age is how long ago a digest's directory was last used.
const USED: &str = ".used";

/// The files a plugin's clients load: everything its manifest names while it
/// runs, and what the plugin list shows of it otherwise.
fn files_of(entry: &Json) -> Vec<String> {
    let parts = contributes(entry);
    let mut paths = vec![text(entry, "icon"), text(parts, "settingsPage")];
    for shot in entry["screenshots"].as_array().into_iter().flatten() {
        paths.push(text(shot, "path"));
    }
    if running(entry) {
        for page in parts["pages"].as_array().into_iter().flatten() {
            paths.push(text(page, "qml"));
        }
        for kind in parts["threadKinds"].as_array().into_iter().flatten() {
            paths.push(text(kind, "rowMark"));
            paths.push(text(kind, "header"));
        }
        for slot in parts["slots"].as_array().into_iter().flatten() {
            paths.push(text(slot, "qml"));
        }
    }
    let mut seen = HashSet::new();
    paths.retain(|path| !path.is_empty() && seen.insert(*path));
    paths.into_iter().map(str::to_owned).collect()
}

/// What the manifest makes of the files: which is whose page, thread look,
/// slot part or picture, and what a shared tab shows of them.
fn roles(entry: &Json) -> String {
    let parts = contributes(entry);
    let rows = |list: &Json, fields: &[&str]| -> Vec<Json> {
        list.as_array()
            .into_iter()
            .flatten()
            .map(|row| fields.iter().map(|field| row[*field].clone()).collect())
            .collect()
    };
    json!([
        text(entry, "id"),
        text(entry, "name"),
        text(entry, "icon"),
        text(parts, "settingsPage"),
        rows(&entry["screenshots"], &["path"]),
        rows(&parts["pages"], &["id", "title", "icon", "qml"]),
        rows(
            &parts["threadKinds"],
            &["kind", "label", "rowMark", "header"]
        ),
        rows(&parts["slots"], &["slot", "order", "qml"]),
    ])
    .to_string()
}

fn bytes(file: &Json) -> Option<Vec<u8>> {
    let content = text(file, "content");
    if text(file, "encoding") == "base64" {
        base64::Engine::decode(&base64::engine::general_purpose::STANDARD, content).ok()
    } else {
        Some(content.as_bytes().to_vec())
    }
}

/// What a set of files is known by: SHA-256 over its roles and each file's
/// path and bytes. Every item goes in after its length, so no two sets put
/// the same bytes in, and a file that did not come is told from an empty one.
fn digest(roles: &str, files: &BTreeMap<String, Result<Vec<u8>, String>>) -> String {
    let mut hash = Sha256::new();
    let mut item = |bytes: &[u8]| {
        hash.update((bytes.len() as u64).to_be_bytes());
        hash.update(bytes);
    };
    item(roles.as_bytes());
    for (path, came) in files {
        item(path.as_bytes());
        match came {
            Ok(bytes) => {
                item(b"came");
                item(bytes);
            }
            Err(_) => item(b"failed"),
        }
    }
    hash.finalize()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

/// Whether `name` is what [`digest`] makes.
fn is_digest(name: &str) -> bool {
    name.len() == 64 && name.bytes().all(|b| b.is_ascii_hexdigit())
}

/// A name safe as one directory of the cache.
fn segment(name: &str) -> String {
    let safe: String = name
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') {
                c
            } else {
                '_'
            }
        })
        .collect();
    if safe.is_empty() || safe == "." || safe == ".." {
        "_".into()
    } else {
        safe
    }
}

fn local_path(dir: &Path, id: &str, path: &str) -> PathBuf {
    let mut file = dir.join(segment(id));
    file.extend(path.split('/').filter(|part| !part.is_empty()).map(segment));
    file
}

fn file_url(path: &Path) -> String {
    Url::from_file_path(path).map_or_else(|()| path.to_string_lossy().into_owned(), String::from)
}

/// Writes `bytes` at `file` unless they are what it holds: what another run
/// left there is never taken for what came. Never half a file under its name.
fn write(file: &Path, bytes: &[u8]) -> std::io::Result<()> {
    if std::fs::read(file).is_ok_and(|held| held == bytes) {
        return Ok(());
    }
    let (Some(dir), Some(name)) = (file.parent(), file.file_name()) else {
        return Err(std::io::ErrorKind::InvalidInput.into());
    };
    std::fs::create_dir_all(dir)?;
    let part = dir.join(format!(
        ".{}.{}",
        name.to_string_lossy(),
        std::process::id()
    ));
    std::fs::write(&part, bytes)?;
    std::fs::rename(&part, file).inspect_err(|_| {
        let _ = std::fs::remove_file(&part);
    })
}

/// Removes the files kept as `digest`.
pub(super) fn remove(root: &Path, digest: &str) {
    let _ = std::fs::remove_dir_all(root.join(digest));
}

/// Removes from `root` the digests no run has used for long, and what
/// versions that kept files by environment and revision left.
pub(super) fn sweep(root: &Path) {
    for dir in std::fs::read_dir(root).into_iter().flatten().flatten() {
        let path = dir.path();
        let used = is_digest(&dir.file_name().to_string_lossy())
            && std::fs::metadata(path.join(USED))
                .or_else(|_| dir.metadata())
                .and_then(|it| it.modified())
                .is_ok_and(|at| at.elapsed().is_ok_and(|age| age < UNUSED));
        if !used && path.is_dir() {
            let _ = std::fs::remove_dir_all(&path);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn set(files: &[(&str, Option<&str>)]) -> BTreeMap<String, Result<Vec<u8>, String>> {
        files
            .iter()
            .map(|(path, came)| {
                let came = came.map(|c| c.as_bytes().to_vec()).ok_or("gone".to_owned());
                ((*path).to_owned(), came)
            })
            .collect()
    }

    #[test]
    fn a_digest_tells_apart_sets_whose_names_and_bytes_run_together() {
        let sets = [
            set(&[("a", Some("bc"))]),
            set(&[("ab", Some("c"))]),
            set(&[("a", Some("b")), ("c", Some(""))]),
            set(&[("a", Some(""))]),
            set(&[("a", None)]),
            set(&[("a", Some("failed"))]),
            set(&[]),
        ];
        let mut digests: Vec<String> = sets.iter().map(|set| digest("[]", set)).collect();
        digests.push(digest("[1]", &sets[0]));
        assert!(digests.iter().all(|it| is_digest(it)));
        let distinct: HashSet<&String> = digests.iter().collect();
        assert_eq!(distinct.len(), digests.len());
        assert_eq!(
            digest("[]", &sets[0]),
            digest("[]", &set(&[("a", Some("bc"))]))
        );
    }

    #[test]
    fn a_path_stays_inside_its_digests_directory() {
        let dir = Path::new("/cache/d");
        assert_eq!(
            local_path(dir, "..", "../../ui//a b.qml"),
            Path::new("/cache/d/_/_/_/ui/a_b.qml")
        );
    }

    #[test]
    fn what_disk_holds_never_stands_in_for_what_came() {
        let root = tempfile::tempdir().unwrap();
        let entry = json!({"id": "p", "revision": "1", "icon": "i.svg"});
        let keep = |content: &str| {
            let mut files = Files::new(1, Want::of(&entry), &entry, None);
            let answer = json!({"revision": "1", "encoding": "utf8", "content": content});
            assert!(files.take("i.svg", Ok(answer)));
            files.keep(root.path(), "p");
            files.kept.unwrap()
        };
        let kept = keep("came");
        let local = root.path().join(&kept.digest).join("p/i.svg");
        std::fs::write(&local, "swapped").unwrap();
        assert_eq!(keep("came").digest, kept.digest);
        assert_eq!(std::fs::read_to_string(&local).unwrap(), "came");
        assert_ne!(keep("other").digest, kept.digest);
        assert_eq!(std::fs::read_to_string(&local).unwrap(), "came");
    }

    #[test]
    fn a_sweep_removes_the_old_layout_and_what_is_long_unused() {
        let root = tempfile::tempdir().unwrap();
        let dir = |name: &str| {
            let dir = root.path().join(name);
            std::fs::create_dir_all(dir.join("p")).unwrap();
            std::fs::write(dir.join(USED), "").unwrap();
            dir
        };
        let (old, used, unused) = (dir("env-1"), dir(&"a".repeat(64)), dir(&"b".repeat(64)));
        let long_ago = std::time::SystemTime::now() - 2 * UNUSED;
        std::fs::File::options()
            .write(true)
            .open(unused.join(USED))
            .and_then(|file| file.set_modified(long_ago))
            .unwrap();
        sweep(root.path());
        assert_eq!(
            (old.exists(), used.exists(), unused.exists()),
            (false, true, false)
        );
    }
}
