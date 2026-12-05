//! tst_CaptureHelperProp (mobile-qt, hal-c2#2072): the capture helper of KDE
//! Plasma and Hyprland on a fake helper in a scratch directory. The user
//! installs, removes, checks and captures, the helper starts failing or
//! recovers, a newer build replaces the bundle, and something else leaves a
//! link where the helper goes. Files change only when install or remove is
//! asked for, and a link is never written through; the state says what is on
//! disk and whether the helper answers; and every capture gets exactly one
//! answer, even one pressed while a check is still running.
#![cfg(unix)]

use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};

use hal_c2_shell::snap_shot::Event;
use hal_c2_shell::snap_shot::helper::{CaptureHelper, Kind, Paths, set_tool_path};
use image::{Rgba, RgbaImage};
use proptest::prelude::*;
use tempfile::TempDir;

/// What the link left where the helper goes points at: a file of its own,
/// whose bytes show whether an install or remove wrote through the link.
const SENTINEL: &[u8] = b"not the helper\n";

#[derive(Clone, Default, Debug)]
struct Model {
    installed: bool,
    stale: bool,
    link: bool,
    failing: bool,
}

impl Model {
    fn status(&self) -> &'static str {
        if self.link {
            "error"
        } else if !self.installed {
            "not-installed"
        } else if self.stale {
            "update-required"
        } else if self.failing {
            "error"
        } else {
            "ready"
        }
    }
}

struct Sut {
    root: TempDir,
    helper: CaptureHelper,
    builds: u32,
    linked: bool,
    captured: u32,
    failed: u32,
}

fn write(path: &Path, bytes: &[u8], executable: bool) {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).unwrap();
    }
    let _ = fs::remove_file(path);
    fs::write(path, bytes).unwrap();
    if executable {
        fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
    }
}

impl Sut {
    fn new(kde: bool) -> Sut {
        let root = tempfile::Builder::new()
            .prefix("capture-helper-")
            .tempdir()
            .unwrap();
        let dir = root.path().to_owned();
        RgbaImage::from_pixel(8, 8, Rgba([0, 139, 139, 255]))
            .save(dir.join("capture.png"))
            .unwrap();
        write(&dir.join("sentinel"), SENTINEL, false);
        for tool in ["kbuildsycoca6", "systemd-run"] {
            write(&dir.join("tools").join(tool), b"#!/bin/sh\nexit 0\n", true);
        }
        set_tool_path(Some(vec![dir.join("tools")]));
        let kind = if kde { Kind::Kde } else { Kind::Hyprland };
        let paths = Paths {
            bundle: dir.join("bundle"),
            data_home: dir.join("data"),
        };
        let mut sut = Sut {
            helper: CaptureHelper::new(kind, paths),
            root,
            builds: 0,
            linked: false,
            captured: 0,
            failed: 0,
        };
        sut.set_failing(false);
        sut.new_build();
        sut
    }

    fn path(&self, name: &str) -> PathBuf {
        self.root.path().join(name)
    }

    fn set_failing(&self, on: bool) {
        write(&self.path("failing"), if on { b"1" } else { b"0" }, false);
    }

    /// A build whose helper differs from every one before it.
    fn new_build(&mut self) {
        self.builds += 1;
        let script = format!(
            r#"#!/bin/sh
# build {}
root='{}'
[ "$(cat "$root/failing")" = 1 ] && exit 1
case "$1" in
  check) echo '{{"feedbackAvailable":false}}' ;;
  capture) cp "$root/capture.png" "$2/capture.png"; echo '{{"window":{{"appName":"App","title":"Title"}}}}' ;;
esac
"#,
            self.builds,
            self.root.path().display()
        );
        write(&self.path("bundle"), script.as_bytes(), true);
    }

    fn count(&mut self, events: &[Event]) {
        for event in events {
            match event {
                Event::Captured(_) => self.captured += 1,
                Event::Failed(_) => self.failed += 1,
                _ => {}
            }
        }
    }

    /// Waits for the run under way and what it started.
    fn settle(&mut self) {
        let events = self.helper.wait();
        self.count(&events);
        assert!(!self.helper.busy());
    }

    fn check(&mut self) {
        let events = self.helper.check();
        self.count(&events);
        self.settle();
    }

    fn perform(&mut self, action: &str) {
        let events = self.helper.perform(action);
        self.count(&events);
        self.settle();
    }

    fn agrees(&self, model: &Model) -> Result<(), TestCaseError> {
        let executable = self.helper.executable();
        let link = fs::symlink_metadata(&executable).is_ok_and(|m| m.file_type().is_symlink());
        let present = fs::symlink_metadata(&executable).is_ok();
        prop_assert_eq!(&self.helper.state().status, model.status());
        prop_assert_eq!(link, model.link);
        prop_assert_eq!(present, model.installed || model.link);
        // Nothing was written through the link, nor did it move.
        prop_assert_eq!(fs::read(self.path("sentinel")).unwrap(), SENTINEL);
        if link {
            prop_assert_eq!(fs::read_link(&executable).unwrap(), self.path("sentinel"));
        }
        Ok(())
    }
}

#[derive(Clone, Debug)]
enum Op {
    Check,
    Install,
    Remove,
    Fail(bool),
    NewBuild,
    /// Something else puts a link where the helper goes, then takes it away.
    Link,
    /// `overlap`: pressed while a check is still running.
    Capture {
        overlap: bool,
    },
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        Just(Op::Check),
        Just(Op::Install),
        Just(Op::Remove),
        any::<bool>().prop_map(Op::Fail),
        Just(Op::NewBuild),
        Just(Op::Link),
        any::<bool>().prop_map(|overlap| Op::Capture { overlap }),
    ]
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 24, ..ProptestConfig::default() })]

    #[test]
    fn the_helpers_files_and_answers_follow_what_the_user_asked(
        kde in any::<bool>(),
        ops in proptest::collection::vec(op(), 1..24),
    ) {
        let mut model = Model::default();
        let mut sut = Sut::new(kde);
        sut.check();
        for op in ops {
            if let Op::Capture { overlap } = op {
                if overlap {
                    let events = sut.helper.check();
                    sut.count(&events);
                }
                let busy = sut.helper.busy();
                let (captured, before) = (sut.captured, sut.captured + sut.failed);
                let events = sut.helper.capture();
                sut.count(&events);
                sut.settle();
                prop_assert_eq!(sut.captured + sut.failed, before + 1);
                prop_assert_eq!(
                    sut.captured > captured,
                    model.status() == "ready" && !busy
                );
                sut.check();
                sut.agrees(&model)?;
                continue;
            }
            match op {
                Op::Check => {}
                Op::Install => {
                    if !model.link {
                        model.installed = true;
                        model.stale = false;
                    }
                    let action = sut.helper.kind().install_action();
                    sut.perform(action);
                }
                Op::Remove => {
                    if !model.link {
                        model.installed = false;
                        model.stale = false;
                    }
                    let action = sut.helper.kind().remove_action();
                    sut.perform(action);
                }
                Op::Fail(on) => {
                    model.failing = on;
                    sut.set_failing(on);
                }
                Op::NewBuild => {
                    model.stale = model.installed;
                    sut.new_build();
                }
                Op::Link => {
                    model.link = !model.link;
                    model.installed = false;
                    model.stale = false;
                    let path = sut.helper.executable();
                    let _ = fs::remove_file(&path);
                    if !sut.linked {
                        fs::create_dir_all(path.parent().unwrap()).unwrap();
                        symlink(sut.path("sentinel"), &path).unwrap();
                    }
                    sut.linked = !sut.linked;
                }
                Op::Capture { .. } => unreachable!(),
            }
            sut.check();
            sut.agrees(&model)?;
        }
        set_tool_path(None);
    }
}
