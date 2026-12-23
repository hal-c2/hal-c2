//! The shell's QML: the bricks (`packages/qml`), this app's own
//! (`apps/desktop/qml`: the entry and the QML half of `HalC2.Shell`) and the
//! layouts it ships (`apps/desktop/examples`), as one import path. build.rs
//! compiles them into the pack a release runs; a `dev-qml` build compiles
//! them at start-up instead (`App::qml_dirs`), with the user's (`<config>/qml` and
//! `<config>/shell.ljos` or `shell.qml`) when there is a config dir, and so
//! do the tests.

use std::path::{Path, PathBuf};

#[cfg(feature = "dev-qml")]
use ljos::dev::Compiled;

/// The key of the entry, `qml/Main.ljos`: the ShellLoader that shows the
/// user's shell, else the built-in `HalC2/Bricks/GlassShell.qml` on
/// macOS and `HalC2/Bricks/DefaultShell.qml` elsewhere.
pub const DEFAULT_SHELL: &str = "Main";

/// The key of `<config>/shell.ljos` or `shell.qml` among the directories'
/// files: a file's key is its name without either extension.
pub const USER_SHELL: &str = "shell";

/// The import path: the user's modules, the bricks' root, this app's, any
/// further roots an app over this shell brings (the phone's `HalC2.Mobile`),
/// then the user's shell.
#[derive(Clone, Debug)]
pub struct Roots {
    pub bricks: PathBuf,
    pub shell: PathBuf,
    /// Roots after this app's own, each once: the layouts the desktop ships
    /// (`minimal/shell.qml`), or another app's modules over the same bricks
    /// and `HalC2.Shell` (apps/mobile's phone QML).
    pub extra: Vec<PathBuf>,
    /// The config dir. Its `qml` comes first, so the user's modules and
    /// brick overrides win (desktop-qt prepends it to the import path), and
    /// its shell (`runtime::USER_SHELLS`), with the files beside it, is
    /// [`USER_SHELL`].
    pub user: Option<PathBuf>,
}

impl Roots {
    /// Where they are in this checkout. `HAL_C2_BRICKS_DIR` names another
    /// copy of `packages/qml` for the bricks (the feature and hub tests read
    /// the bricks at run time, so a saved test program shows a QML fix
    /// failing only when pointed at a copy with the fix reverted; see
    /// `apps/desktop/shell/tests/features/main.rs`). It is not
    /// `HAL_C2_QML_DIR`, which holds the bricks and the entry together.
    pub fn checkout() -> Roots {
        Roots::checkout_with(std::env::var_os("HAL_C2_BRICKS_DIR"))
    }

    /// [`Roots::checkout`] with the bricks override given, empty meaning
    /// none.
    pub fn checkout_with(bricks: Option<std::ffi::OsString>) -> Roots {
        let app = Path::new(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .expect("shell/ is in the app");
        let bricks = bricks
            .filter(|d| !d.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| app.join("../../packages/qml"));
        Roots {
            bricks,
            shell: app.join("qml"),
            extra: vec![app.join("examples")],
            user: None,
        }
    }

    /// `dir` holding both: `dir/HalC2/Bricks` and the entry (a release lays
    /// them out so).
    pub fn one(dir: PathBuf) -> Roots {
        Roots {
            bricks: dir.clone(),
            shell: dir,
            extra: Vec::new(),
            user: None,
        }
    }

    /// These with the user's files in `config_dir`.
    pub fn with_user(self, config_dir: PathBuf) -> Roots {
        Roots {
            user: Some(config_dir),
            ..self
        }
    }

    /// The directories, in order, each once. `<config>/qml` only while it is
    /// there, as desktop-qt looks on each load, and the config dir only
    /// while it has a shell (`shell.ljos` or `shell.qml`), so that its
    /// plugins are not compiled for nothing.
    pub fn dirs(&self) -> Result<Vec<PathBuf>, String> {
        let canonical = |p: &Path| {
            p.canonicalize()
                .map_err(|e| format!("{}: {e}", p.display()))
        };
        let user = self.user.as_deref();
        let mut dirs = Vec::new();
        if let Some(modules) = user.map(|u| u.join("qml")).filter(|m| m.is_dir()) {
            dirs.push(canonical(&modules)?);
        }
        dirs.push(canonical(&self.bricks)?);
        dirs.push(canonical(&self.shell)?);
        for root in &self.extra {
            dirs.push(canonical(root)?);
        }
        if let Some(user) = user.filter(|u| crate::runtime::user_shell(u).is_some()) {
            dirs.push(canonical(user)?);
        }
        let mut once = Vec::new();
        for dir in dirs {
            if !once.contains(&dir) {
                once.push(dir);
            }
        }
        Ok(once)
    }
}

/// Compiles the roots against the standard modules and `HalC2.Shell`, as
/// `App::qml_dirs` does for the app, printing nothing: for a `dev-qml`
/// build's `--check`, which shows what it found itself.
#[cfg(feature = "dev-qml")]
pub fn compile(roots: &Roots) -> Result<Compiled, String> {
    let dirs = roots.dirs()?;
    let snapshot = ljos::engine();
    crate::register(&snapshot);
    let paths: Vec<&Path> = dirs.iter().map(PathBuf::as_path).collect();
    ljos::dev::compile_quiet(&paths, Some(&snapshot)).map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_bricks_override_replaces_only_the_bricks() {
        let plain = Roots::checkout_with(None);
        assert!(plain.bricks.ends_with("../../packages/qml"));
        let over = Roots::checkout_with(Some("/elsewhere/qml".into()));
        assert_eq!(over.bricks, PathBuf::from("/elsewhere/qml"));
        assert_eq!(over.shell, plain.shell);
        let empty = Roots::checkout_with(Some("".into()));
        assert_eq!(empty.bricks, plain.bricks);
    }

    #[test]
    fn another_apps_roots_come_after_this_ones_and_before_the_users_shell() {
        let dir = tempfile::tempdir().unwrap();
        let made = |name: &str| {
            let path = dir.path().join(name);
            std::fs::create_dir_all(&path).unwrap();
            path.canonicalize().unwrap()
        };
        let (bricks, shell, phone, user) =
            (made("bricks"), made("shell"), made("phone"), made("user"));
        std::fs::write(user.join("shell.ljos"), "").unwrap();
        let roots = Roots {
            bricks: bricks.clone(),
            shell: shell.clone(),
            extra: vec![phone.clone(), bricks.clone()],
            user: Some(user.clone()),
        };
        assert_eq!(
            roots.dirs().unwrap(),
            [bricks.clone(), shell.clone(), phone.clone(), user.clone()]
        );
    }
}
