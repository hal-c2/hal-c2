//! The saved environments as the user and the system change them: the part of
//! mobile-qt's `tst_EnvironmentCatalogProp` that `catalog_prop.rs` does not
//! walk (a disk that stops taking writes, a keyring that loses a credential,
//! the record file damaged as a crash leaves it, and no credential in any
//! file), with the two regressions that property found.

// A disk that stops taking writes is a Unix permission bit here.
#![cfg(unix)]

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::rc::Rc;

use hal_c2_shell::saved_environments::{
    EnvironmentCatalog, FILE, MemorySecretStore, SavedEnvironment, SecretStore, credential_missing,
    profile_missing,
};
use proptest::prelude::*;

const IDS: [&str; 3] = ["studio", "laptop", "pi"];
const DAMAGED: &str = r#"{"version": 1, "environments": [{"id": "stu"#;

#[derive(Clone, Debug)]
enum Op {
    Save {
        id: usize,
        label: usize,
        located: bool,
        n: u32,
    },
    Forget(usize),
    Refuse(bool),
    Unreadable(bool),
    LoseCredential(usize),
    Lock(bool),
    Damage,
    Reload,
    Connect(usize),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        3 => (0..IDS.len(), 0..3usize, prop::bool::weighted(0.8), 0..1_000_000u32)
            .prop_map(|(id, label, located, n)| Op::Save { id, label, located, n }),
        1 => (0..IDS.len()).prop_map(Op::Forget),
        1 => any::<bool>().prop_map(Op::Refuse),
        1 => any::<bool>().prop_map(Op::Unreadable),
        1 => (0..IDS.len()).prop_map(Op::LoseCredential),
        1 => any::<bool>().prop_map(Op::Lock),
        1 => Just(Op::Damage),
        2 => Just(Op::Reload),
        2 => (0..IDS.len()).prop_map(Op::Connect),
    ]
}

#[derive(Clone, Debug, Default)]
struct Saved {
    label: String,
    located: bool,
}

#[derive(Default)]
struct Model {
    /// What the catalog lists, in the order saved.
    listed: Vec<(String, Saved)>,
    /// What the keyring holds, whatever the record file says.
    keyring: BTreeMap<String, String>,
    refusing: bool,
    unreadable: bool,
    locked: bool,
    damaged_on_disk: bool,
    set_aside: usize,
}

impl Model {
    fn find(&self, id: &str) -> Option<&Saved> {
        self.listed.iter().find(|(k, _)| k == id).map(|(_, s)| s)
    }
}

/// A keyring the test can look into, as `MemorySecretStore` is shared.
struct Keys(Rc<MemorySecretStore>);

impl SecretStore for Keys {
    fn write(&self, key: &str, secret: &str) -> Result<(), String> {
        self.0.write(key, secret)
    }
    fn read(&self, key: &str) -> Option<String> {
        self.0.read(key)
    }
    fn remove(&self, key: &str) {
        self.0.remove(key)
    }
}

/// The records directory, taking writes again when dropped so it can go.
struct Records(PathBuf);

impl Records {
    fn lock(&self, locked: bool) {
        use std::os::unix::fs::PermissionsExt;
        let mode = if locked { 0o500 } else { 0o700 };
        std::fs::set_permissions(&self.0, std::fs::Permissions::from_mode(mode)).unwrap();
    }
}

/// Whether taking a directory's write bit stops writes into it: not for
/// root (or a CAP_DAC_OVERRIDE container), where the cases that need a disk
/// that takes no writes skip rather than pass on a write that went through.
fn locking_holds() -> bool {
    let dir = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let records = Records(dir.path().join("probe"));
    std::fs::create_dir_all(&records.0).unwrap();
    records.lock(true);
    let wrote = std::fs::write(records.0.join("probe"), b"").is_ok();
    records.lock(false);
    if wrote {
        eprintln!("skipped: a directory without its write bit still takes writes here (root?)");
    }
    !wrote
}

impl Drop for Records {
    fn drop(&mut self) {
        self.lock(false);
    }
}

fn files(dir: &Path, out: &mut Vec<PathBuf>) {
    for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
        let path = entry.path();
        if path.is_dir() {
            files(&path, out);
        } else {
            out.push(path);
        }
    }
}

fn environment(id: &str, label: &str, located: bool) -> SavedEnvironment {
    SavedEnvironment {
        id: id.into(),
        label: label.into(),
        origin: if located {
            format!("http://{id}.local:3773")
        } else {
            String::new()
        },
        expires_at: String::new(),
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(64))]

    #[test]
    fn the_catalog_lists_what_was_saved_sets_a_damaged_file_aside_and_keeps_credentials_off_disk(
        ops in prop::collection::vec(op(), 1..40),
    ) {
        if !locking_holds() {
            return Ok(());
        }
        let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let records = Records(home.path().join("records"));
        std::fs::create_dir_all(&records.0).unwrap();
        let path = records.0.join(FILE);
        let keys = Rc::new(MemorySecretStore::default());
        let open = || EnvironmentCatalog::open(&path, Rc::new(Keys(keys.clone())));
        let mut catalog = open();
        let mut asides: Vec<String> = Vec::new();
        let mut model = Model::default();

        for op in ops {
            match op {
                Op::Save { id, label, located, n } => {
                    let id = IDS[id];
                    let label = ["Studio", "", "Pi"][label];
                    let credential = format!("secret-{n}-c0ffee");
                    let refused = catalog.save(environment(id, label, located), &credential);
                    prop_assert_eq!(refused.is_err(), model.refusing || model.locked);
                    if let Err(why) = &refused {
                        let named = if label.is_empty() { id } else { label };
                        prop_assert!(why.starts_with(named), "{why}");
                    }
                    if !model.refusing {
                        if model.locked {
                            let had = model.keyring.contains_key(id);
                            if model.unreadable || !had {
                                if model.find(id).is_some() {
                                    model.keyring.insert(id.into(), credential);
                                } else {
                                    model.keyring.remove(id);
                                }
                            }
                        } else {
                            model.keyring.insert(id.into(), credential);
                            model.listed.retain(|(k, _)| k != id);
                            model.listed.push((id.into(), Saved { label: label.into(), located }));
                            model.damaged_on_disk = false;
                        }
                    }
                }
                Op::Forget(id) => {
                    let id = IDS[id];
                    let forgotten = catalog.forget(id);
                    // One that a disk taking no writes cannot forget stays,
                    // credential and all, and says so.
                    if model.locked && model.listed.iter().any(|(k, _)| k == id) {
                        prop_assert!(forgotten.is_err());
                        continue;
                    }
                    prop_assert!(forgotten.is_ok(), "{forgotten:?}");
                    model.keyring.remove(id);
                    let before = model.listed.len();
                    model.listed.retain(|(k, _)| k != id);
                    if model.listed.len() != before { model.damaged_on_disk = false; }
                }
                Op::Refuse(on) => { keys.refusing.set(on); model.refusing = on; }
                Op::Unreadable(on) => { keys.unreadable.set(on); model.unreadable = on; }
                Op::LoseCredential(id) => {
                    keys.secrets.borrow_mut().remove(IDS[id]);
                    model.keyring.remove(IDS[id]);
                }
                Op::Lock(on) => { records.lock(on); model.locked = on; }
                Op::Damage => {
                    if model.locked { continue; }
                    std::fs::write(&path, DAMAGED).unwrap();
                    model.damaged_on_disk = true;
                }
                Op::Reload => {
                    // A damaged file is set aside by writing beside it.
                    if model.locked && model.damaged_on_disk { continue; }
                    let before = asides.len();
                    catalog = open();
                    if !catalog.damaged().is_empty() { asides.push(catalog.damaged().into()); }
                    if model.damaged_on_disk {
                        model.listed.clear();
                        model.damaged_on_disk = false;
                        model.set_aside += 1;
                    }
                    if asides.len() != before {
                        let aside = std::fs::read_to_string(asides.last().unwrap()).unwrap();
                        prop_assert!(aside.starts_with(DAMAGED));
                        prop_assert!(!asides[..before].contains(asides.last().unwrap()));
                    }
                }
                Op::Connect(id) => {
                    let id = IDS[id];
                    let connection = catalog.connect(id);
                    let kept = model.keyring.get(id);
                    match model.find(id) {
                        Some(saved) if saved.located => {
                            if model.refusing || model.unreadable || kept.is_none() {
                                prop_assert_eq!(&connection.blocked, &credential_missing(id));
                                prop_assert!(connection.credential.is_empty());
                            } else {
                                prop_assert!(connection.blocked.is_empty());
                                prop_assert_eq!(Some(&connection.credential), kept);
                                prop_assert_eq!(&connection.environment.id, id);
                            }
                        }
                        _ => {
                            prop_assert_eq!(&connection.blocked, &profile_missing(id));
                            prop_assert!(connection.credential.is_empty());
                        }
                    }
                }
            }
            let listed: Vec<(String, String, bool)> = catalog
                .environments()
                .iter()
                .map(|e| (e.id.clone(), e.label.clone(), e.complete()))
                .collect();
            let expected: Vec<(String, String, bool)> = model
                .listed
                .iter()
                .map(|(id, s)| (id.clone(), s.label.clone(), s.located))
                .collect();
            prop_assert_eq!(listed, expected);
            let held: BTreeMap<String, String> =
                keys.secrets.borrow().iter().map(|(k, v)| (k.clone(), v.clone())).collect();
            prop_assert_eq!(held, model.keyring.clone());
            prop_assert_eq!(asides.len(), model.set_aside);
            // No credential is in any file the catalog wrote or set aside.
            let mut all = Vec::new();
            files(&records.0, &mut all);
            for file in all {
                prop_assert!(!std::fs::read_to_string(&file).unwrap_or_default().contains("c0ffee"));
            }
        }
    }
}

#[test]
fn a_second_damaged_record_is_set_aside_too() {
    let dir = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let path = dir.path().join(FILE);
    let store = Rc::new(MemorySecretStore::default());
    let mut asides: Vec<String> = Vec::new();
    for round in 0..3 {
        std::fs::write(
            &path,
            format!(r#"{{"version": 1, "environments": [{{"id": "r{round}"#),
        )
        .unwrap();
        let catalog = EnvironmentCatalog::open(&path, store.clone() as Rc<dyn SecretStore>);
        assert!(!catalog.damaged().is_empty());
        assert!(!asides.contains(&catalog.damaged().to_owned()));
        asides.push(catalog.damaged().into());
    }
    for (round, aside) in asides.iter().enumerate() {
        let text = std::fs::read_to_string(aside).unwrap();
        assert!(text.ends_with(&format!("\"r{round}")));
    }
}

fn locked_catalog() -> (
    tempfile::TempDir,
    Records,
    Rc<MemorySecretStore>,
    EnvironmentCatalog,
) {
    let dir = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let records = Records(dir.path().join("records"));
    std::fs::create_dir_all(&records.0).unwrap();
    let keys = Rc::new(MemorySecretStore::default());
    let catalog = EnvironmentCatalog::open(&records.0.join(FILE), Rc::new(Keys(keys.clone())));
    (dir, records, keys, catalog)
}

#[test]
fn one_not_saved_again_keeps_its_credential() {
    if !locking_holds() {
        return;
    }
    let (_dir, records, _keys, mut catalog) = locked_catalog();
    let studio = environment("studio", "Studio", true);
    catalog.save(studio.clone(), "first").unwrap();
    records.lock(true);
    let refused = catalog.save(studio, "second");
    records.lock(false);
    assert!(refused.is_err());
    assert_eq!(catalog.connect("studio").credential, "first");
}

#[test]
fn one_not_saved_again_on_an_unreadable_keyring_keeps_a_credential() {
    if !locking_holds() {
        return;
    }
    let (_dir, records, keys, mut catalog) = locked_catalog();
    let studio = environment("studio", "Studio", true);
    catalog.save(studio.clone(), "first").unwrap();
    records.lock(true);
    keys.unreadable.set(true);
    let refused = catalog.save(studio, "second");
    keys.unreadable.set(false);
    records.lock(false);
    assert!(refused.is_err());
    assert_eq!(catalog.connect("studio").credential, "second");
}
