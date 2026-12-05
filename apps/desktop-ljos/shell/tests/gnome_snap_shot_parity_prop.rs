//! Snap Shot on GNOME (`GnomeSnapShot`) on a fake GNOME Shell and a scratch
//! XDG_DATA_HOME, the port of mobile-qt's tests/prop/tst_GnomeSnapShotProp.cpp.
//! GNOME answers late and the user asks for setup steps and captures
//! meanwhile. Only the newest answer counts; setup reports checking exactly
//! while it waits on something the user asked for; the extension's files
//! change only by an install the user chose in a status that allows it, and
//! whatever was replaced is kept; one capture at a time.
//!
//! GNOME's answers reach the Rust backend oldest first (a `Reply` names no
//! call), so unlike the Qt model this one never answers a newer inspection
//! before an older: a stale answer is any answer with another still owed.

use std::cell::RefCell;
use std::fs;
use std::path::{Path, PathBuf};
use std::rc::Rc;

use hal_c2_shell::snap_shot::gnome::{
    self, Capture, Extension, GnomeShell, GnomeSnapShot, Metadata, Paths, Reply, UUID,
};
use hal_c2_shell::snap_shot::{Backend, Event, Session, Shortcut};
use proptest::prelude::*;
use serde_json::json;

const BUNDLED: f64 = 2.0;

fn metadata_json(version: f64) -> String {
    json!({"uuid": UUID, "version": version, "shell-version": ["47"]}).to_string()
}

fn bundled_metadata() -> Metadata {
    Metadata {
        version: BUNDLED,
        shell_versions: vec!["47".into()],
    }
}

struct FakePortal {
    captures: Rc<RefCell<usize>>,
}

impl Backend for FakePortal {
    fn session(&self) -> Session {
        Session {
            ready: true,
            mode: hal_c2_shell::snap_shot::Mode::Portal,
            backend: "picker".into(),
            desktop: "gnome".into(),
            ..Session::default()
        }
    }
    fn shortcut(&self) -> Shortcut {
        Shortcut::default()
    }
    fn capture(&mut self) -> Vec<Event> {
        *self.captures.borrow_mut() += 1;
        Vec::new()
    }
}

/// What the fake GNOME Shell was asked and has not answered, and what it
/// has answered but the backend has not taken.
#[derive(Default)]
struct Shell {
    inspects: usize,
    enables: usize,
    captures: usize,
    flashes: Vec<bool>,
    replies: Vec<Reply>,
}

struct FakeShell(Rc<RefCell<Shell>>);

impl GnomeShell for FakeShell {
    fn inspect(&mut self) {
        self.0.borrow_mut().inspects += 1;
    }
    fn set_enabled(&mut self, _on: bool) {
        self.0.borrow_mut().enables += 1;
    }
    fn capture(&mut self, _bus_name: &str, flash: bool) {
        let mut shell = self.0.borrow_mut();
        shell.captures += 1;
        shell.flashes.push(flash);
    }
    fn replies(&mut self) -> Vec<Reply> {
        std::mem::take(&mut self.0.borrow_mut().replies)
    }
}

fn write(path: &Path, content: &str) {
    fs::write(path, content).expect("a scratch file");
}

struct Sut {
    home: tempfile::TempDir,
    _bundle: tempfile::TempDir,
    backend: GnomeSnapShot,
    shell: Rc<RefCell<Shell>>,
    portal_captures: Rc<RefCell<usize>>,
    png: Vec<u8>,
    captured: usize,
    failed: usize,
    setup_failed: usize,
}

impl Sut {
    fn new() -> Sut {
        let home = tempfile::tempdir().expect("a scratch home");
        let bundle = tempfile::tempdir().expect("a scratch bundle");
        write(
            &bundle.path().join("metadata.json"),
            &metadata_json(BUNDLED),
        );
        write(&bundle.path().join("extension.js"), "// extension");
        write(
            &bundle.path().join("bundle.json"),
            &json!({"files": ["metadata.json", "extension.js"]}).to_string(),
        );
        let shell = Rc::new(RefCell::new(Shell::default()));
        let portal_captures = Rc::new(RefCell::new(0));
        let mut png = Vec::new();
        image::DynamicImage::ImageRgba8(image::RgbaImage::from_pixel(
            4,
            4,
            image::Rgba([255, 0, 0, 255]),
        ))
        .write_to(&mut std::io::Cursor::new(&mut png), image::ImageFormat::Png)
        .expect("a png");
        let mut backend = GnomeSnapShot::new(
            Box::new(FakePortal {
                captures: portal_captures.clone(),
            }),
            Box::new(FakeShell(shell.clone())),
            Paths {
                bundle: bundle.path().to_owned(),
                data_home: home.path().to_owned(),
                rename: None,
            },
        );
        let _ = backend.probe();
        Sut {
            home,
            _bundle: bundle,
            backend,
            shell,
            portal_captures,
            png,
            captured: 0,
            failed: 0,
            setup_failed: 0,
        }
    }

    fn target(&self) -> PathBuf {
        self.home.path().join("gnome-shell/extensions").join(UUID)
    }

    fn count(&mut self, events: Vec<Event>) {
        for event in events {
            match event {
                Event::Captured(_) => self.captured += 1,
                Event::Failed(_) => self.failed += 1,
                Event::SetupFailed(_) => self.setup_failed += 1,
                _ => {}
            }
        }
    }

    fn reply(&mut self, reply: Reply) {
        self.shell.borrow_mut().replies.push(reply);
        let events = self.backend.arrive();
        self.count(events);
    }

    fn set_installed(&self, version: f64) {
        let target = self.target();
        let _ = fs::remove_dir_all(&target);
        fs::create_dir_all(&target).expect("the extension folder");
        write(&target.join("metadata.json"), &metadata_json(version));
    }

    fn installed(&self) -> f64 {
        gnome::metadata(&self.target()).map_or(0.0, |found| found.version)
    }

    /// The versions kept under capture-*/<UUID>/, lowest first; a backup
    /// without the extension in it counts as version 0.
    fn backups(&self) -> Vec<f64> {
        let mut kept: Vec<f64> = fs::read_dir(self.home.path().join("hal-c2/extension-backups"))
            .map(|entries| {
                entries
                    .flatten()
                    .filter(|entry| entry.file_name().to_string_lossy().starts_with("capture-"))
                    .map(|entry| {
                        gnome::metadata(&entry.path().join(UUID)).map_or(0.0, |found| found.version)
                    })
                    .collect()
            })
            .unwrap_or_default();
        kept.sort_by(f64::total_cmp);
        kept
    }
}

#[derive(Clone, Debug)]
enum Action {
    Install,
    Enable,
    Disable,
}

#[derive(Clone, Debug)]
enum Op {
    Refresh,
    Answer(Extension),
    Perform(&'static str),
    AnswerEnable(bool),
    SetInstalled(f64),
    SetEffects(bool),
    Capture,
    AnswerCapture(u8),
}

fn extension() -> impl Strategy<Value = Extension> {
    (
        prop_oneof![Just("47.2"), Just("47.2"), Just("44.1")],
        prop_oneof![Just(""), Just(""), Just(""), Just("GNOME did not respond.")],
        prop_oneof![Just(true), Just(true), Just(false)],
        prop::option::of(1..5i32),
        prop::option::of(1..4i32),
        0..3i32,
    )
        .prop_map(
            |(shell_version, failure, user_extensions_enabled, state, version, service)| {
                Extension {
                    failure: failure.into(),
                    shell_version: shell_version.into(),
                    user_extensions_enabled,
                    state,
                    version: version.map(f64::from),
                    error: String::new(),
                    service,
                }
            },
        )
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        Just(Op::Refresh),
        extension().prop_map(Op::Answer),
        extension().prop_map(Op::Answer),
        extension().prop_map(Op::Answer),
        prop_oneof![
            Just("install-extension"),
            Just("enable-extension"),
            Just("disable-extension"),
            Just("install-kde-helper")
        ]
        .prop_map(Op::Perform),
        prop_oneof![
            Just("install-extension"),
            Just("enable-extension"),
            Just("disable-extension"),
            Just("install-kde-helper")
        ]
        .prop_map(Op::Perform),
        any::<bool>().prop_map(Op::AnswerEnable),
        prop_oneof![Just(1.0), Just(2.0), Just(3.0)].prop_map(Op::SetInstalled),
        any::<bool>().prop_map(Op::SetEffects),
        Just(Op::Capture),
        (0..3u8).prop_map(Op::AnswerCapture),
    ]
}

struct Model {
    /// What GNOME has yet to answer, oldest first answered.
    inspects: usize,
    /// The step the user chose, riding on the newest inspection.
    action: Option<Action>,
    extension: Option<Extension>,
    status: Option<String>,
    enabling: bool,
    working: bool,
    installed: f64,
    /// The versions an install replaced, lowest first.
    backups: Vec<f64>,
    setup_failed: usize,
    capturing: bool,
    captured: usize,
    failed: usize,
    portal_captures: usize,
    flash: bool,
}

impl Model {
    fn answering(&self) -> bool {
        self.extension
            .as_ref()
            .is_some_and(|extension| extension.service == 1 || extension.service == 2)
    }

    fn settled(&mut self, failure: bool) {
        self.working = false;
        self.enabling = false;
        self.action = None;
        if failure {
            self.setup_failed += 1;
        }
        self.inspects += 1;
    }

    fn answered(&mut self, answer: &Extension) {
        self.inspects -= 1;
        // Another answer is still owed: this one is stale.
        if self.inspects > 0 {
            return;
        }
        let installed = (self.installed != 0.0).then(|| Metadata {
            version: self.installed,
            shell_versions: vec!["47".into()],
        });
        let status = gnome::status(answer, &bundled_metadata(), installed.as_ref()).status;
        self.extension = Some(answer.clone());
        self.status = Some(status.clone());
        let Some(action) = self.action.clone() else {
            return;
        };
        match action {
            Action::Install => {
                if self.installed > BUNDLED {
                    return self.settled(true);
                }
                if status != "not-installed" && status != "update-required" {
                    return self.settled(true);
                }
                if self.installed != 0.0 {
                    self.backups.push(self.installed);
                    self.backups.sort_by(f64::total_cmp);
                }
                self.installed = BUNDLED;
                self.settled(false);
            }
            Action::Enable if status != "disabled" => self.settled(true),
            Action::Enable | Action::Disable => self.enabling = true,
        }
    }
}

fn check(model: &Model, sut: &Sut) -> Result<(), TestCaseError> {
    let session = sut.backend.session();
    let shell = sut.shell.borrow();
    prop_assert_eq!(shell.inspects, model.inspects);
    prop_assert_eq!(session.ready, model.status.is_some());
    prop_assert_eq!(
        session.checking,
        model.working || (model.status.is_some() && model.inspects > 0)
    );
    prop_assert_eq!(sut.installed(), model.installed);
    prop_assert_eq!(sut.backups(), model.backups.clone());
    prop_assert_eq!(sut.setup_failed, model.setup_failed);
    prop_assert_eq!(shell.captures, usize::from(model.capturing));
    prop_assert_eq!(shell.enables, usize::from(model.enabling));
    prop_assert_eq!(*sut.portal_captures.borrow(), model.portal_captures);
    prop_assert_eq!(sut.captured, model.captured);
    prop_assert_eq!(sut.failed, model.failed);
    let setup = sut.backend.setup();
    prop_assert_eq!(setup.is_some(), model.status.is_some());
    if let (Some(setup), Some(status)) = (setup, &model.status) {
        prop_assert_eq!(
            setup.access_ready,
            status == "unsupported" || (status == "enabled" && model.answering())
        );
    }
    Ok(())
}

fn run(ops: Vec<Op>) -> Result<(), TestCaseError> {
    let mut sut = Sut::new();
    let mut model = Model {
        inspects: 1,
        action: None,
        extension: None,
        status: None,
        enabling: false,
        working: false,
        installed: 0.0,
        backups: Vec::new(),
        setup_failed: 0,
        capturing: false,
        captured: 0,
        failed: 0,
        portal_captures: 0,
        flash: false,
    };
    check(&model, &sut)?;
    for op in ops {
        match op {
            Op::Refresh => {
                if !model.working {
                    model.inspects += 1;
                }
                let events = sut.backend.refresh();
                sut.count(events);
            }
            Op::Answer(extension) => {
                if model.inspects == 0 {
                    continue;
                }
                model.answered(&extension);
                sut.shell.borrow_mut().inspects -= 1;
                sut.reply(Reply::Inspected(extension));
            }
            Op::Perform(action) => {
                if action == "install-kde-helper" {
                    model.setup_failed += 1;
                } else if !model.working {
                    model.working = true;
                    model.action = Some(match action {
                        "install-extension" => Action::Install,
                        "enable-extension" => Action::Enable,
                        _ => Action::Disable,
                    });
                    model.inspects += 1;
                }
                let events = sut.backend.perform(action);
                sut.count(events);
            }
            Op::AnswerEnable(ok) => {
                if !model.enabling {
                    continue;
                }
                model.settled(!ok);
                sut.shell.borrow_mut().enables -= 1;
                sut.reply(Reply::Enabled(if ok {
                    String::new()
                } else {
                    "GNOME has not loaded the extension.".into()
                }));
            }
            Op::SetInstalled(version) => {
                model.installed = version;
                sut.set_installed(version);
            }
            Op::SetEffects(flash) => {
                model.flash = flash;
                sut.backend.set_effects(flash, false);
            }
            Op::Capture => {
                let before = sut.shell.borrow().flashes.len();
                let was_capturing = model.capturing;
                if model.answering() {
                    model.capturing = true;
                } else {
                    model.portal_captures += 1;
                }
                let events = sut.backend.capture();
                sut.count(events);
                check(&model, &sut)?;
                // A capture under way is the only one.
                let shell = sut.shell.borrow();
                if was_capturing {
                    prop_assert_eq!(shell.flashes.len(), before);
                }
                if model.capturing && !was_capturing {
                    let service = model.extension.as_ref().map_or(0, |e| e.service);
                    prop_assert_eq!(
                        *shell.flashes.last().expect("a capture was asked"),
                        model.flash && service == 2
                    );
                }
                continue;
            }
            Op::AnswerCapture(outcome) => {
                if !model.capturing {
                    continue;
                }
                model.capturing = false;
                if outcome == 0 {
                    model.captured += 1;
                } else {
                    model.failed += 1;
                }
                sut.shell.borrow_mut().captures -= 1;
                let capture = match outcome {
                    0 => Capture {
                        png: sut.png.clone(),
                        ..Capture::default()
                    },
                    1 => Capture {
                        png: b"not a png".to_vec(),
                        ..Capture::default()
                    },
                    _ => Capture {
                        error: "Another HAL-C2 instance is capturing a window. Try again.".into(),
                        ..Capture::default()
                    },
                };
                sut.reply(Reply::Captured(capture));
            }
        }
        check(&model, &sut)?;
    }
    Ok(())
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(96))]

    #[test]
    fn the_newest_answer_counts_checking_follows_what_is_asked_files_change_only_by_a_chosen_install_one_capture_at_a_time(
        ops in proptest::collection::vec(op(), 1..40),
    ) {
        run(ops)?;
    }
}
