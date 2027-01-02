//! `workspace`, desktop-qt's WorkspaceController: the header and the
//! composer's context strip for the route's thread (a draft too), from the
//! MC. Publishes `workspace` in the ShellWorkspaceState shape (packages/
//! contracts shell.ts) less the terminal fields, which `Terminals` owns. The
//! thread and its project are store rows, the checkout's git status the MC's
//! `vcs` shape, the refs `vcs.listRefs`, the editors each environment's
//! `config`.
//!
//! It takes every `workspace.*` action: `workspace.newThread` opens a draft
//! in the header's project (`thread.new`), `workspace.openPullRequest` the
//! checkout's pull request in the browser, `workspace.previousWorktree`
//! points a draft at the worktree `previousWorktree` ({label} or null)
//! offers. `workspace.titleMenu` is the thread menu's, which sees it first.
//! `workspace.runScript` runs an action only in a trusted project; otherwise it
//! and `workspace.trustProject` ask before updating the project's trust.
//!
//! A draft's checkout (mode, start from origin, branch, worktree, the machine
//! it runs on) lives here, keyed by draft id, and [`launch`] turns it into
//! the thread the composer launches.
//!
//! What other controllers read ([`place`], [`git`], [`checkout`],
//! [`launch`], [`environment_config`], [`local_config`]) is kept on the
//! engine beside the controller, so they read it while the workspace is
//! running (a terminal started by `workspace.runScript` asks where it
//! starts). Every editor and file manager the shell starts, the workspace's
//! or another controller's, goes through [`open_here`], which starts it only
//! on this machine.

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::rc::Rc;

use ljos::prelude::Engine;
use serde_json::{Map, json};

use crate::bridge::Bridge;
use crate::commands::Commands;
use crate::controller::{self, Controller, Init, Me};
use crate::controllers::drafts;
use crate::controllers::menus::Menus;
use crate::controllers::navigation::{self, Route};
use crate::controllers::saved_environments::SavedEnvironments;
use crate::controllers::settings::Settings;
use crate::controllers::terminals::Terminals;
use crate::controllers::thread_menu::ThreadMenu;
use crate::controllers::toasts::{DEFAULT_TIMEOUT_MS, Toasts};
use crate::json::Json;
use crate::mc::{Mc, McError, SubId};
use crate::project::scripts;
use crate::sidebar_model;
use crate::store;
use crate::this_machine;

/// packages/contracts EDITORS, in the order the picker offers them.
const EDITORS: &[(&str, &str)] = &[
    ("default", "Default Editor"),
    ("cursor", "Cursor"),
    ("trae", "Trae"),
    ("kiro", "Kiro"),
    ("vscode", "VS Code"),
    ("vscode-insiders", "VS Code Insiders"),
    ("vscodium", "VSCodium"),
    ("zed", "Zed"),
    ("antigravity", "Antigravity"),
    ("idea", "IntelliJ IDEA"),
    ("aqua", "Aqua"),
    ("clion", "CLion"),
    ("datagrip", "DataGrip"),
    ("dataspell", "DataSpell"),
    ("goland", "GoLand"),
    ("phpstorm", "PhpStorm"),
    ("pycharm", "PyCharm"),
    ("rider", "Rider"),
    ("rubymine", "RubyMine"),
    ("rustrover", "RustRover"),
    ("webstorm", "WebStorm"),
    ("file-manager", "File Manager"),
];

// Device settings keys.
const LAST_EDITOR: &str = "lastEditor";
const LAST_SCRIPTS: &str = "lastProjectScripts";

/// A new thread's checkout, or the mode picked for a server thread that has
/// not started yet.
#[derive(Clone, Debug, PartialEq)]
pub struct Checkout {
    /// "local" or "worktree".
    pub env_mode: String,
    pub start_from_origin: bool,
    pub branch: Option<String>,
    pub worktree_path: Option<String>,
    /// "Run on" another machine's checkout; empty keeps the draft's own.
    pub environment_id: String,
    pub project_id: String,
    /// The user picked the machine, their own included: balancing leaves
    /// the thread there (Launch::tied).
    pub manual: bool,
}

impl Default for Checkout {
    fn default() -> Self {
        Checkout {
            env_mode: "local".into(),
            start_from_origin: false,
            branch: None,
            worktree_path: None,
            environment_id: String::new(),
            project_id: String::new(),
            manual: false,
        }
    }
}

/// Where the route's thread is and what its terminals start in.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Place {
    pub environment_id: String,
    pub thread_id: String,
    pub project_id: String,
    /// Empty for a server thread.
    pub draft_id: String,
    /// Empty while the MC does not know the project.
    pub root: String,
    /// Empty without a worktree.
    pub worktree_path: String,
    /// None from an older MC means trusted.
    pub trusted: Option<bool>,
    pub scripts: Vec<Json>,
}

impl Place {
    pub fn thread_key(&self) -> String {
        format!("{}:{}", self.environment_id, self.thread_id)
    }

    pub fn cwd(&self) -> &str {
        if self.worktree_path.is_empty() {
            &self.root
        } else {
            &self.worktree_path
        }
    }
}

/// The checkout's git status as the MC's `vcs` shape has it.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Git {
    pub local: Map<String, Json>,
    /// Empty while unknown.
    pub remote: Map<String, Json>,
}

/// Where a draft's first message starts its thread: the environment and
/// project it runs in, and the MC's `workspaceStrategy` for
/// `orchestration.launchThread` ({type: "root" | "existing_worktree" |
/// "worktree", ...}), or `problem` when it cannot start yet. `tied` when the
/// user chose where it runs (a machine, a branch or a worktree), so it is not
/// placed on another machine.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Launch {
    pub environment_id: String,
    pub project_id: String,
    pub strategy: Map<String, Json>,
    pub problem: String,
    pub tied: bool,
}

type Hook = Rc<dyn Fn(&Engine)>;
/// What the cache answered, waiting to run on the window's engine.
type Answers = Rc<RefCell<Vec<Box<dyn FnOnce(&Engine)>>>>;

/// The workspace's state others read, on the engine.
#[derive(Default)]
struct Shared {
    place: RefCell<Option<Place>>,
    git: RefCell<Option<Git>>,
    git_error: RefCell<String>,
    /// Another machine's `config` while the route is there.
    config_environment: RefCell<String>,
    config_elsewhere: RefCell<Map<String, Json>>,
    /// Whose config the hooks last heard of.
    config_source: RefCell<ConfigSource>,
    checkouts: RefCell<HashMap<String, Checkout>>,
    place_changed: RefCell<Vec<Hook>>,
    git_changed: RefCell<Vec<Hook>>,
    config_changed: RefCell<Vec<Hook>>,
    /// The providers each environment last reported, kept in the cache
    /// between runs, until it reports them again.
    kept_providers: RefCell<HashMap<String, Vec<Json>>>,
    /// The cache's answers, run by [`deliver`] on this window's engine.
    answered: Answers,
}

/// Runs what the cache answered the workspace (`threads::deliver`).
pub fn deliver(engine: &Engine) {
    let answered = std::mem::take(&mut *shared(engine).answered.borrow_mut());
    for answer in answered {
        answer(engine);
    }
}

/// Asks the cache, `then` running with the answer in [`deliver`].
fn ask_cache<T: 'static>(
    engine: &Engine,
    ask: impl FnOnce(&crate::cache::LocalCache, Box<dyn FnOnce(T)>),
    then: impl FnOnce(&Engine, T) + 'static,
) {
    let Some(cache) = store::cache(engine) else {
        return;
    };
    let answered = shared(engine).answered.clone();
    ask(
        &cache,
        Box::new(move |value| {
            answered
                .borrow_mut()
                .push(Box::new(move |engine| then(engine, value)));
        }),
    );
}

fn shared(engine: &Engine) -> Rc<Shared> {
    Bridge::of(engine).extension::<Shared>(engine)
}

/// Runs each hook once no controller is running.
fn emit(engine: &Engine, hooks: &RefCell<Vec<Hook>>) {
    let hooks = hooks.borrow().clone();
    for hook in hooks {
        Bridge::of(engine).defer(engine, move |engine| hook(engine));
    }
}

/// The route's thread or draft: where it is, its root and worktree; none
/// on another page, or for a thread the shell does not list (yet).
pub fn place(engine: &Engine) -> Option<Place> {
    shared(engine).place.borrow().clone()
}

/// A changed file's path as the status lists it, as a filesystem path. Status
/// paths start at the repository's top (`workingTree.rootPath`), which a
/// project in a subfolder is not; an MC that sends no `rootPath` leaves the
/// checkout's folder to resolve against.
pub fn status_file_path(root: &str, cwd: &str, path: &str) -> String {
    let base = if root.is_empty() { cwd } else { root };
    if path.starts_with('/') || base.is_empty() {
        path.to_owned()
    } else {
        format!("{}/{path}", base.trim_end_matches('/'))
    }
}

/// The route's checkout status; none while unknown or not followed.
pub fn git(engine: &Engine) -> Option<Git> {
    shared(engine).git.borrow().clone()
}

/// Why the checkout's status could not be followed (a machine that is
/// unreachable).
pub fn git_error(engine: &Engine) -> String {
    shared(engine).git_error.borrow().clone()
}

/// After the route's thread, its root or worktree changed.
pub fn on_place_changed(engine: &Engine, f: impl Fn(&Engine) + 'static) {
    shared(engine).place_changed.borrow_mut().push(Rc::new(f));
}

/// After [`git`] changed.
pub fn on_git_changed(engine: &Engine, f: impl Fn(&Engine) + 'static) {
    shared(engine).git_changed.borrow_mut().push(Rc::new(f));
}

/// After [`environment_config`] may have changed.
pub fn on_config_changed(engine: &Engine, f: impl Fn(&Engine) + 'static) {
    shared(engine).config_changed.borrow_mut().push(Rc::new(f));
}

/// The ServerConfig of the route's environment: the shell's own
/// (`Settings::config`), or the one watched on the other machine the route is
/// on (empty until it arrives, and while that machine is down).
pub fn environment_config(engine: &Engine) -> Map<String, Json> {
    let shared = shared(engine);
    let source = config_source(engine);
    let mut config = if !source.elsewhere {
        Settings::of(engine).config()
    } else if source.environment_id == *shared.config_environment.borrow() {
        shared.config_elsewhere.borrow().clone()
    } else {
        Map::new()
    };
    // Until it reports them, the providers it reported last, so a new task
    // can still offer their models. Live always wins, even an empty list.
    if !config.contains_key("providers")
        && source.served
        && let Some(kept) = shared.kept_providers.borrow().get(&source.environment_id)
    {
        config.insert("providers".into(), Json::Array(kept.clone()));
    }
    config
}

/// Whose config [`environment_config`] gives. A change of it changes the
/// config without anything arriving: a route to a machine that is down
/// watches nothing, as the route before it may not have.
#[derive(Clone, Default, PartialEq)]
struct ConfigSource {
    environment_id: String,
    /// Another machine's, not the shell's own MC's.
    elsewhere: bool,
    /// An MC of the cluster serves it, so what it reported last stands in.
    served: bool,
}

fn config_source(engine: &Engine) -> ConfigSource {
    let own = controller::mc(engine).map(|mc| mc.environment());
    let elsewhere = shared(engine)
        .place
        .borrow()
        .as_ref()
        .map(|p| p.environment_id.clone())
        .filter(|env| Some(env) != own.as_ref());
    let (environment_id, elsewhere) = match elsewhere {
        Some(env) => (env, true),
        None => (own.unwrap_or_default(), false),
    };
    let served = store::with(engine, |s| s.serves_environment(&environment_id));
    ConfigSource {
        environment_id,
        elsewhere,
        served,
    }
}

/// What the cache kept of each environment's providers, under what
/// arrived live meanwhile.
fn load_kept_providers(engine: &Engine) {
    ask_cache(
        engine,
        |cache, reply| cache.load_providers(reply),
        |engine, kept: HashMap<String, Vec<Json>>| {
            let shared = shared(engine);
            let mut any = false;
            {
                // What arrived live meanwhile is newer.
                let mut held = shared.kept_providers.borrow_mut();
                for (environment, list) in kept {
                    held.entry(environment).or_insert_with(|| {
                        any = true;
                        list
                    });
                }
            }
            if any {
                emit(engine, &shared.config_changed);
            }
        },
    );
}

/// Keeps `providers` as what `environment_id` last reported.
fn keep_providers(engine: &Engine, environment_id: &str, providers: Option<&Json>) {
    let Some(Json::Array(list)) = providers else {
        return;
    };
    if environment_id.is_empty() {
        return;
    }
    let shared = shared(engine);
    if shared.kept_providers.borrow().get(environment_id) == Some(list) {
        return;
    }
    shared
        .kept_providers
        .borrow_mut()
        .insert(environment_id.to_owned(), list.clone());
    if let Some(cache) = store::cache(engine) {
        cache.store_providers(environment_id, list.clone());
    }
}

/// Every branch list kept of `environment_id` lacks a change to its
/// repository (a new branch, a checkout on another one).
fn forget_refs(engine: &Engine, environment_id: &str) {
    if let Some(cache) = store::cache(engine) {
        cache.forget_refs(environment_id);
    }
}

/// The route's environment's provider entries.
pub fn providers_of(engine: &Engine) -> Vec<Map<String, Json>> {
    environment_config(engine)
        .get("providers")
        .and_then(Json::as_array)
        .map(|providers| {
            providers
                .iter()
                .filter_map(|p| p.as_object().cloned())
                .collect()
        })
        .unwrap_or_default()
}

/// A draft's checkout as the user left it (defaults for one never touched).
pub fn checkout(engine: &Engine, draft_id: &str) -> Checkout {
    shared(engine)
        .checkouts
        .borrow()
        .get(draft_id)
        .cloned()
        .unwrap_or_default()
}

/// Sets a draft's checkout (a new thread on another thread's branch); the
/// workspace follows once no controller is running.
pub fn set_checkout(engine: &Engine, draft_id: &str, checkout: Checkout) {
    shared(engine)
        .checkouts
        .borrow_mut()
        .insert(draft_id.to_owned(), checkout);
    refresh(engine);
}

/// The draft is gone (sent or discarded).
pub fn forget_draft(engine: &Engine, draft_id: &str) {
    shared(engine).checkouts.borrow_mut().remove(draft_id);
}

/// Several models chosen for the route's draft: each starts in a worktree
/// of its own, so there is no workspace left to choose.
fn each_model_gets_worktree(engine: &Engine) -> bool {
    place(engine).is_some_and(|here| {
        !here.draft_id.is_empty()
            && crate::controllers::composer::kept::read(engine, |d| {
                d.drafts
                    .get(&here.draft_id)
                    .is_some_and(|k| k.multiple_models.is_some())
            })
    })
}

/// Resolves the route again (a draft moved, say), once no controller is
/// running.
pub fn refresh(engine: &Engine) {
    Bridge::of(engine).defer(engine, |engine| {
        controller::with::<Workspace, _>(engine, |c, engine| c.refresh(engine));
    });
}

/// Asks the MC to read the route's checkout status again.
pub fn refresh_git(engine: &Engine) {
    controller::with::<Workspace, _>(engine, |c, engine| c.refresh_git(engine));
}

/// The ServerConfig of this machine, whose editors and file manager open
/// the route's files: [`environment_config`] when the route runs here, else
/// the shell's own (`Settings::config`).
pub fn local_config(engine: &Engine) -> Map<String, Json> {
    let here = place(engine).is_some_and(|p| this_machine::hosts(engine, &p.environment_id));
    if here {
        environment_config(engine)
    } else {
        Settings::of(engine).config()
    }
}

/// Opens `path` of the route's environment in `editor_id` of this machine
/// (the preferred one when empty), or shows it in the file manager
/// (`reveal`), through [`open_here`]. False when this machine has no such
/// editor, or the workspace is busy.
pub fn open_in_editor(engine: &Engine, editor_id: &str, path: &str, reveal: bool) -> bool {
    controller::with::<Workspace, _>(engine, |c, engine| {
        c.open_in_editor(engine, editor_id, path, reveal)
    })
    .unwrap_or(false)
}

/// What the user is told when a file cannot be opened on this machine.
pub const FILES_ELSEWHERE: &str = "The files are on another machine and can't be opened here yet.";

/// What showing a file in its folder is called on the machine that does it.
fn reveal_label(environment: &Map<String, Json>) -> &'static str {
    let platform = environment.get("platform");
    let os = platform
        .and_then(|p| p.get("os"))
        .and_then(Json::as_str)
        .unwrap_or_default();
    let wsl = platform
        .and_then(|p| p.get("wsl"))
        .and_then(Json::as_bool)
        .unwrap_or(false);
    match os {
        "darwin" => "Reveal in Finder",
        "win32" => "Reveal in File Explorer",
        _ if wsl => "Reveal in File Explorer",
        "linux" => "Reveal in Files",
        _ => "Reveal in file manager",
    }
}

/// The editors that open a folder over SSH from a deep link, and the
/// commands that say one is installed (REMOTE_CAPABLE_EDITOR_IDS in
/// packages/contracts).
const SSH_EDITORS: &[(&str, &[&str])] = &[
    ("cursor", &["cursor"]),
    ("vscode", &["code"]),
    ("vscode-insiders", &["code-insiders"]),
    ("vscodium", &["codium"]),
    ("zed", &["zed", "zeditor"]),
];

/// `buildRemoteOpenUrl` in packages/contracts. A Windows path is `/C:/...`
/// in a vscode-remote URI; Zed resolves a rooted path on the system drive.
pub fn ssh_open_url(editor: &str, host: &str, absolute_path: &str) -> Option<String> {
    SSH_EDITORS.iter().find(|(id, _)| *id == editor)?;
    let mut path = absolute_path.replace('\\', "/");
    if !path.starts_with('/') {
        path.insert(0, '/');
    }
    let zed = editor == "zed";
    if zed && path.len() >= 4 && path[..4].eq_ignore_ascii_case("/C:/") {
        path.replace_range(..3, "");
    }
    let segments: Vec<String> = path.split('/').map(percent_encode).collect();
    let host = percent_encode(host);
    let prefix = if zed {
        format!("://ssh/{host}")
    } else {
        format!("://vscode-remote/ssh-remote+{host}")
    };
    Some(format!("{editor}{prefix}{}", segments.join("/")))
}

/// Every byte but RFC 3986's unreserved ones, as `QUrl::toPercentEncoding`.
fn percent_encode(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for byte in text.bytes() {
        if byte.is_ascii_alphanumeric() || b"-._~".contains(&byte) {
            out.push(byte as char);
        } else {
            out.push_str(&format!("%{byte:02X}"));
        }
    }
    out
}

/// The SSH editors installed on this computer. No MC can say that for it. A
/// desktop launch can miss PATH entries, so finding none leaves VS Code,
/// whose link the operating system answers or refuses.
fn installed_ssh_editors(path: &std::ffi::OsStr) -> Vec<String> {
    let dirs: Vec<std::path::PathBuf> = std::env::split_paths(path).collect();
    let mut found: Vec<String> = SSH_EDITORS
        .iter()
        .filter(|(_, commands)| {
            commands
                .iter()
                .any(|command| dirs.iter().any(|dir| dir.join(command).is_file()))
        })
        .map(|(id, _)| (*id).to_owned())
        .collect();
    if found.is_empty() {
        found.push("vscode".into());
    }
    found
}

/// Where a file of an environment is on this machine: `path`, and the MC on
/// this machine that starts apps there (`launcher`), or why there is none
/// (`problem`, what the user is told).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct LocalPath {
    pub path: String,
    pub launcher: String,
    pub problem: String,
}

/// `path` on `environment_id` as a path on this machine, handed to `done`
/// once no controller is running. Every editor and file manager the shell
/// starts goes through it. A machine's own files are where they are; another
/// cluster member's are in the folder the shell's MC mounts for it
/// (`files.localPath`), when that MC runs here. An MC on another machine
/// (paired directly, or behind an SSH forward) mounts nothing here.
pub fn local_path_for(
    engine: &Engine,
    environment_id: &str,
    path: &str,
    done: impl FnOnce(&Engine, LocalPath) + 'static,
) {
    let elsewhere = LocalPath {
        problem: FILES_ELSEWHERE.into(),
        ..LocalPath::default()
    };
    if this_machine::hosts(engine, environment_id) {
        let local = LocalPath {
            path: path.to_owned(),
            launcher: environment_id.to_owned(),
            problem: String::new(),
        };
        return Bridge::of(engine).defer(engine, move |engine| done(engine, local));
    }
    let Some(mc) =
        controller::mc(engine).filter(|mc| this_machine::hosts(engine, &mc.environment()))
    else {
        return Bridge::of(engine).defer(engine, move |engine| done(engine, elsewhere));
    };
    let shell_mc = mc.environment();
    let launcher = shell_mc.clone();
    mc.call(
        &shell_mc,
        "files.localPath",
        json!({ "environmentId": environment_id, "path": path }),
        Box::new(move |engine, result| {
            let answer = result.map(object);
            let local = answer.as_ref().map(|a| text(a, "path")).unwrap_or_default();
            let message = answer
                .as_ref()
                .map(|a| text(a, "message"))
                .unwrap_or_default();
            // An MC from before files.localPath has no folders to offer.
            if answer.is_err() || local.is_empty() {
                let problem = if answer.is_err() || message.is_empty() {
                    elsewhere.problem
                } else {
                    message
                };
                done(
                    engine,
                    LocalPath {
                        problem,
                        ..LocalPath::default()
                    },
                );
            } else {
                done(
                    engine,
                    LocalPath {
                        path: local,
                        launcher,
                        problem: String::new(),
                    },
                );
            }
        }),
    );
}

/// Hears an [`open_here`]'s error, `None` when the app started.
pub type OpenDone = Box<dyn FnOnce(&Engine, Option<String>)>;

/// Starts `editor` (`file-manager` with `reveal`) on this machine at `path`
/// of `environment_id`, through an MC that runs here; never on another
/// machine. When [`local_path_for`] has nothing it tells the user why.
/// `failure` titles the toast of an MC that could not start it, and `done`
/// hears its error (empty for none given) instead when set.
pub fn open_here(
    engine: &Engine,
    environment_id: &str,
    path: &str,
    editor: &str,
    reveal: bool,
    failure: &str,
    done: Option<OpenDone>,
) {
    let editor = editor.to_owned();
    let failure = failure.to_owned();
    local_path_for(engine, environment_id, path, move |engine, local| {
        if local.path.is_empty() {
            match done {
                Some(done) => done(engine, Some(local.problem)),
                // The reason is the whole message: no "An error occurred."
                // under it.
                None => {
                    controller::with::<Toasts, _>(engine, |t, engine| {
                        t.show(
                            engine,
                            "error",
                            &local.problem,
                            "",
                            None,
                            DEFAULT_TIMEOUT_MS,
                        )
                    });
                }
            }
            return;
        }
        let Some(mc) = controller::mc(engine) else {
            return;
        };
        let mut payload = json!({ "cwd": local.path, "editor": editor });
        if reveal {
            payload["reveal"] = true.into();
        }
        mc.call(
            &local.launcher,
            "shell.openInEditor",
            payload,
            Box::new(move |engine, result| {
                let error = result.err().map(|e| e.message);
                match done {
                    Some(done) => done(engine, error),
                    None => {
                        if let Some(error) = error {
                            controller::with::<Toasts, _>(engine, |t, engine| {
                                t.error(engine, &failure, &error)
                            });
                        }
                    }
                }
            }),
        );
    });
}

/// The bootstrap of a thread's first turn, from the checkout the header
/// shows: a new worktree off the picked (else current) branch, the worktree
/// picked, or the project folder. A folder that is not a repository always
/// starts in the folder.
pub fn launch(engine: &Engine, draft_id: &str) -> Launch {
    let mut launch = Launch::default();
    let Some(draft) = drafts::draft(engine, draft_id) else {
        launch.problem = "This draft no longer points to an available project.".into();
        return launch;
    };
    let shared = shared(engine);
    let checkout = checkout(engine, draft_id);
    let moved = !checkout.environment_id.is_empty();
    launch.environment_id = if moved {
        checkout.environment_id.clone()
    } else {
        draft.environment_id
    };
    launch.project_id = if moved {
        checkout.project_id.clone()
    } else {
        draft.project_id
    };
    launch.tied =
        moved || checkout.manual || checkout.branch.is_some() || checkout.worktree_path.is_some();
    // The checkout's status is known only for the draft the window shows.
    let shown = shared
        .place
        .borrow()
        .as_ref()
        .is_some_and(|p| p.draft_id == draft_id);
    let git = shared.git.borrow().clone();
    let repo = !(shown && git.as_ref().is_some_and(|g| !is_repo(&g.local)));
    let current = if shown {
        current_branch(git.as_ref())
    } else {
        String::new()
    };
    let branch = checkout.branch.clone().or_else(|| {
        if !shown {
            None
        } else if checkout.env_mode == "worktree" && checkout.worktree_path.is_none() {
            base_branch(git.as_ref(), checkout.start_from_origin)
        } else {
            (!current.is_empty()).then_some(current)
        }
    });
    let with_branch = |mut strategy: Map<String, Json>| {
        if let Some(branch) = &branch {
            strategy.insert("branch".into(), branch.clone().into());
        }
        strategy
    };
    if let Some(worktree) = &checkout.worktree_path {
        launch.strategy = with_branch(object(json!({
            "type": "existing_worktree",
            "worktreePath": worktree,
        })));
    } else if repo && checkout.env_mode == "worktree" {
        let Some(branch) = &branch else {
            launch.problem = "Select a base branch before sending in New worktree mode.".into();
            return launch;
        };
        launch.strategy = object(json!({ "type": "worktree", "baseRef": branch }));
        if checkout.start_from_origin {
            launch
                .strategy
                .insert("startFromOrigin".into(), true.into());
        }
    } else {
        launch.strategy = with_branch(object(json!({ "type": "root" })));
    }
    launch
}

fn object(value: Json) -> Map<String, Json> {
    match value {
        Json::Object(map) => map,
        _ => Map::new(),
    }
}

fn text(row: &Map<String, Json>, key: &str) -> String {
    row.get(key)
        .and_then(Json::as_str)
        .unwrap_or_default()
        .to_owned()
}

fn optional_text(row: &Map<String, Json>, key: &str) -> Option<String> {
    row.get(key)
        .and_then(Json::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
}

fn nullable(value: &str) -> Json {
    if value.is_empty() {
        Json::Null
    } else {
        value.into()
    }
}

/// Whether the place is in a Git checkout: a worktree always is, a folder
/// until its status says otherwise.
fn repository(engine: &Engine, here: &Place) -> bool {
    !here.worktree_path.is_empty() || git(engine).as_ref().is_none_or(|g| is_repo(&g.local))
}

fn is_repo(local: &Map<String, Json>) -> bool {
    local.get("isRepo").and_then(Json::as_bool).unwrap_or(true)
}

fn current_branch(git: Option<&Git>) -> String {
    match git {
        Some(git) if is_repo(&git.local) => text(&git.local, "refName"),
        _ => String::new(),
    }
}

/// The base of a new worktree nobody picked one for: the checkout's branch,
/// or from origin the branch origin's HEAD names (the checkout's when that is
/// not known).
fn base_branch(git: Option<&Git>, from_origin: bool) -> Option<String> {
    let default = git
        .filter(|g| from_origin && is_repo(&g.local))
        .map(|g| text(&g.local, "defaultRefName"))
        .unwrap_or_default();
    let branch = if default.is_empty() {
        current_branch(git)
    } else {
        default
    };
    (!branch.is_empty()).then_some(branch)
}

/// More than one machine is in reach: a cluster, or other paired MCs.
fn clustered(engine: &Engine) -> bool {
    let mut machines = store::with(engine, |s| s.environments());
    machines.sort();
    machines.dedup();
    machines.len() > 1
}

/// A new ref's name: trimmed, whitespace runs as "-".
fn ref_name(raw: &str) -> String {
    raw.split_whitespace().collect::<Vec<_>>().join("-")
}

/// The local branch of a remote ref: "origin/feature/x" is "feature/x".
fn local_branch_of(remote_ref: &str) -> String {
    match remote_ref.find('/') {
        Some(slash) if slash > 0 && slash + 1 < remote_ref.len() => {
            remote_ref[slash + 1..].to_owned()
        }
        _ => remote_ref.to_owned(),
    }
}

/// WorkspaceController::machineLabel: a machine's own name; for the one
/// being used, unless it is a generic one ("local"). Then the name the user
/// saved it under, then "This device" for the one being used and its id for
/// another.
fn machine_label(primary: bool, own: &str, saved: &str, id: &str) -> String {
    let generic = |label: &str| {
        let lowered = label.trim().to_lowercase();
        lowered.is_empty() || primary && (lowered == "local" || lowered == "local environment")
    };
    if !generic(own) {
        own.trim().to_owned()
    } else if !generic(saved) {
        saved.trim().to_owned()
    } else if primary {
        "This device".into()
    } else {
        id.to_owned()
    }
}

/// A worktree's temporary branch (`hal-c2/<8 hex>` or `hal-c2/<uuid v4>`),
/// which a thread's branch does not follow.
fn temporary_branch(reference: &str) -> bool {
    let lowered = reference.trim().to_lowercase();
    let Some(rest) = lowered.strip_prefix("hal-c2/") else {
        return false;
    };
    let hex = |s: &str, n: usize| s.len() == n && s.bytes().all(|b| b.is_ascii_hexdigit());
    if hex(rest, 8) {
        return true;
    }
    let parts: Vec<&str> = rest.split('-').collect();
    parts.len() == 5
        && hex(parts[0], 8)
        && hex(parts[1], 4)
        && hex(parts[2], 4)
        && parts[2].starts_with('4')
        && hex(parts[3], 4)
        && parts[3].starts_with(['8', '9', 'a', 'b'])
        && hex(parts[4], 12)
}

/// BranchToolbar.logic resolvePreviousWorktreeSeed's answer.
struct PreviousWorktree {
    branch: Option<String>,
    worktree_path: String,
}

pub struct Workspace {
    bridge: Bridge,
    mc: Rc<dyn Mc>,
    me: Me<Workspace>,
    active: bool,
    published: Option<Json>,

    /// Picked before an empty server thread's first message, by thread key.
    pending: HashMap<String, Checkout>,
    /// The branch a switch is taking the thread to, until the checkout says
    /// so.
    optimistic_branch: Option<String>,
    switching: bool,

    /// The checkout's git status (`vcs` shape).
    vcs: Option<SubId>,
    vcs_key: String,
    /// Editors of environments other than the MC's own (`config` shape); the
    /// MC's own come with `Settings`.
    config: Option<SubId>,

    /// The ref list: loaded when the picker opens or its search changes.
    query: String,
    refs_cwd: String,
    refs: Vec<Json>,
    refs_total: i64,
    /// Where the next page starts; none once the list is whole.
    refs_next_cursor: Option<i64>,
    refs_loading_more: bool,
    refs_loading: bool,
    /// The list shown is the MC's answer, or the whole one the cache kept.
    refs_live: bool,
    refs_kept: bool,
    refs_generation: Rc<Cell<u64>>,

    /// In memory as well as on the device, by project ("env:projectId").
    last_script: HashMap<String, String>,
    rename_request_id: i64,
    /// A thread asked to rename before it was shown.
    rename_wanted: String,
    /// The SSH editors found on PATH, looked for again only when it changes.
    ssh_editors: RefCell<Option<(std::ffi::OsString, Vec<String>)>>,
}

impl Drop for Workspace {
    fn drop(&mut self) {
        if let Some(id) = self.vcs.take() {
            self.mc.unsubscribe(id);
        }
        if let Some(id) = self.config.take() {
            self.mc.unsubscribe(id);
        }
    }
}

impl Controller for Workspace {
    fn new(init: Init<'_, Self>) -> Self {
        Workspace {
            bridge: init.bridge,
            mc: init.mc,
            me: init.me,
            active: false,
            published: None,
            pending: HashMap::new(),
            optimistic_branch: None,
            switching: false,
            vcs: None,
            vcs_key: String::new(),
            config: None,
            query: String::new(),
            refs_cwd: String::new(),
            refs: Vec::new(),
            refs_total: 0,
            refs_next_cursor: None,
            refs_loading_more: false,
            refs_loading: false,
            refs_live: false,
            refs_kept: false,
            refs_generation: Rc::new(Cell::new(0)),
            last_script: HashMap::new(),
            rename_request_id: 0,
            rename_wanted: String::new(),
            ssh_editors: RefCell::new(None),
        }
    }

    fn activate(&mut self, engine: &Engine) {
        if self.active {
            return;
        }
        self.active = true;
        let later = |me: &Me<Workspace>, f: fn(&mut Workspace, &Engine)| {
            let me = me.clone();
            move |engine: &Engine| {
                let me = me.clone();
                Bridge::of(engine).defer(engine, move |engine| me.run(engine, f));
            }
        };
        store::on_changed(engine, later(&self.me, Workspace::refresh));
        let route = later(&self.me, Workspace::refresh);
        self.bridge
            .watch(engine, "route", move |engine, _| route(engine));
        // A draft moved, or the one shown went.
        drafts::on_changed(engine, later(&self.me, Workspace::refresh));
        let settings = Settings::of(engine);
        let publish = later(&self.me, Workspace::publish);
        settings.on_config_changed(move |engine| {
            if let Some(mc) = controller::mc(engine) {
                let config = Settings::of(engine).config();
                keep_providers(engine, &mc.environment(), config.get("providers"));
            }
            publish(engine);
            emit(engine, &shared(engine).config_changed);
        });
        load_kept_providers(engine);
        // A shell with no MC of its own (the phone) has no cache until a
        // session opens it.
        crate::on_opened(engine, |engine, _| load_kept_providers(engine));
        settings.on_device_changed(later(&self.me, Workspace::publish));
        // The environment's default actions reach every project without its
        // own.
        settings.on_settings_changed(later(&self.me, Workspace::refresh));
        // The Open in shortcut: the route's folder in the preferred editor.
        let commands = Commands::of(engine);
        let open_favorite = "editor.openFavorite";
        let me = self.me.clone();
        commands.add(
            engine,
            open_favorite,
            &crate::keybindings::command_label(open_favorite),
            move |engine| me.run(engine, |c, engine| c.open_folder(engine, "")),
        );
        commands.set_listed(engine, open_favorite, false);
        let previous = "composer.previousWorktree";
        let me = self.me.clone();
        commands.add(
            engine,
            previous,
            &crate::keybindings::command_label(previous),
            move |engine| me.run(engine, |c, engine| c.use_previous_worktree(engine)),
        );
        self.refresh(engine);
    }

    fn handle(&mut self, engine: &Engine, action: &str, payload: &Json) -> bool {
        if !self.active || !action.starts_with("workspace.") {
            return false;
        }
        let arg = |key: &str| payload[key].as_str().unwrap_or_default().to_owned();
        if action == "workspace.rename.begin" {
            let thread_key = arg("threadKey");
            if place(engine).is_some_and(|p| p.thread_key() == thread_key) {
                self.rename_request_id += 1;
                self.publish(engine);
            } else {
                // The route is on its way there.
                self.rename_wanted = thread_key;
            }
            return true;
        }
        // The header's project: a new thread there (the drafts' `thread.new`).
        if action == "workspace.newThread" {
            self.bridge.dispatch(engine, "thread.new", Json::Null);
            return true;
        }
        // Its thread is the one the editor was opened on, whatever is shown.
        if action == "workspace.rename" {
            self.rename(engine, &arg("threadKey"), &arg("title"));
            return true;
        }
        let Some(here) = place(engine) else {
            return true;
        };
        match action {
            "workspace.openPullRequest" => self.open_pull_request(engine),
            "workspace.previousWorktree" => self.use_previous_worktree(engine),
            "workspace.openInEditor" => self.open_folder(engine, &arg("editorId")),
            "workspace.openFile" => self.open_file_in_editor(engine, &arg("path")),
            "workspace.trustProject" => self.ask_to_trust(engine, &here),
            "workspace.runScript" => self.run_script(engine, &here, &arg("scriptId")),
            // A command from a reply: run, but not remembered as a script.
            "workspace.runCommand" => {
                let command = arg("command").trim().to_owned();
                controller::with::<Terminals, _>(engine, |t, engine| {
                    t.run_command(engine, "Chat code block", &command)
                });
            }
            "workspace.branch.search" => {
                self.query = arg("query");
                self.load_refs(engine);
            }
            "workspace.branch.select" => self.select_branch(engine, &here, &arg("name")),
            "workspace.branch.create" => self.create_branch(engine, &here, &arg("name")),
            "workspace.branch.more" => self.load_more_refs(engine),
            "workspace.branch.copy" => {
                // The branch the header names ("Copy branch name").
                let branch = self.build(engine)["branch"]
                    .as_str()
                    .unwrap_or_default()
                    .to_owned();
                if !branch.is_empty() {
                    controller::with::<ThreadMenu, _>(engine, |menu, engine| {
                        menu.copy(
                            engine,
                            &branch,
                            "Branch name copied",
                            "Failed to copy branch name",
                        )
                    });
                }
            }
            "workspace.envMode.set" => self.set_env_mode(engine, &arg("mode")),
            "workspace.startFromOrigin.set" => {
                if !here.draft_id.is_empty() {
                    let enabled = payload["enabled"].as_bool().unwrap_or(false);
                    self.update_checkout(engine, |c| c.start_from_origin = enabled);
                }
            }
            "workspace.environment.set" => {
                let environment_id = arg("environmentId");
                let mut key = arg("key");
                if key.is_empty() {
                    // An older sender names only the machine: its checkout of
                    // this project.
                    key = self
                        .environment_choices(engine)
                        .0
                        .iter()
                        .find(|c| c["environmentId"].as_str() == Some(environment_id.as_str()))
                        .and_then(|c| c["key"].as_str())
                        .unwrap_or_default()
                        .to_owned();
                }
                if key == "auto" {
                    self.auto_balance(engine);
                } else {
                    self.set_environment(engine, &key);
                }
            }
            _ => {}
        }
        true
    }
}

impl Workspace {
    // --- Where the route is ---------------------------------------------

    fn resolve(&self, engine: &Engine) -> Option<Place> {
        let mut place = Place::default();
        match navigation::shown(engine) {
            Route::Thread(key) => {
                // A thread the shell does not list (yet: a member's rows come
                // once it joins).
                let row = store::with(engine, |s| s.thread_row(&key).cloned())?;
                place.environment_id = key.split_once(':').map_or(key.as_str(), |(e, _)| e).into();
                place.thread_id = text(&row, "id");
                place.project_id = text(&row, "projectId");
                place.worktree_path = optional_text(&row, "worktreePath").unwrap_or_default();
            }
            Route::Draft(id) => {
                let draft = drafts::draft(engine, &id)?;
                let checkout = checkout(engine, &id);
                let moved = !checkout.environment_id.is_empty();
                place.environment_id = if moved {
                    checkout.environment_id
                } else {
                    draft.environment_id
                };
                place.project_id = if moved {
                    checkout.project_id
                } else {
                    draft.project_id
                };
                place.thread_id = draft.thread_id;
                place.draft_id = id;
                place.worktree_path = checkout.worktree_path.unwrap_or_default();
            }
            _ => return None,
        }
        let project = self.project_row(engine, &place);
        place.root = text(&project, "workspaceRoot");
        // A project the shell does not list fails closed, as the MC's lookup
        // does; a record without the flag predates trust and is trusted.
        let unknown = !place.project_id.is_empty() && project.is_empty();
        place.trusted = Some(
            !unknown
                && project
                    .get("trusted")
                    .and_then(Json::as_bool)
                    .unwrap_or(true),
        );
        // Its own actions, else its environment's defaults (Settings →
        // Project, Actions).
        let settings = if place.environment_id == self.mc.environment() {
            Json::Object(Settings::of(engine).settings())
        } else if place.environment_id == *shared(engine).config_environment.borrow() {
            shared(engine)
                .config_elsewhere
                .borrow()
                .get("settings")
                .cloned()
                .unwrap_or(Json::Null)
        } else {
            Json::Null
        };
        let own = project
            .get("scripts")
            .and_then(Json::as_array)
            .cloned()
            .unwrap_or_default();
        place.scripts = scripts::resolve(&settings, &place.project_id, &own);
        Some(place)
    }

    fn project_row(&self, engine: &Engine, place: &Place) -> Map<String, Json> {
        store::with(engine, |s| {
            s.project_row(&place.environment_id, &place.project_id)
                .cloned()
        })
        .unwrap_or_default()
    }

    fn refresh(&mut self, engine: &Engine) {
        if !self.active {
            return;
        }
        let next = self.resolve(engine);
        let shared = shared(engine);
        let previous = shared.place.replace(next.clone());
        let changed = next != previous;
        let other_thread = match (&next, &previous) {
            (Some(a), Some(b)) => a.thread_key() != b.thread_key(),
            _ => true,
        };
        if other_thread {
            self.optimistic_branch = None;
            self.query.clear();
        }
        if next
            .as_ref()
            .is_some_and(|p| p.thread_key() == self.rename_wanted)
        {
            self.rename_wanted.clear();
            self.rename_request_id += 1;
        }
        self.follow(engine, next.as_ref().map_or("", |p| p.cwd()));
        // Another machine's editors; one that is unreachable ends the watch
        // at once, so it waits for the machine to be back.
        let elsewhere = next
            .as_ref()
            .map(|p| p.environment_id.clone())
            .filter(|env| {
                *env != self.mc.environment() && store::with(engine, |s| s.environment_online(env))
            });
        let rewatched = self.watch_config(engine, elsewhere.as_deref().unwrap_or(""));
        let source = config_source(engine);
        let moved = *shared.config_source.borrow() != source;
        if moved {
            *shared.config_source.borrow_mut() = source;
        }
        if rewatched || moved {
            emit(engine, &shared.config_changed);
        }
        // The row caught up with the switch.
        if self.optimistic_branch.is_some()
            && next.as_ref().is_some_and(|p| p.draft_id.is_empty())
            && optional_text(&self.thread_row(engine), "branch") == self.optimistic_branch
            && !self.switching
        {
            self.optimistic_branch = None;
        }
        if changed {
            emit(engine, &shared.place_changed);
        }
        self.publish(engine);
    }

    fn thread_row(&self, engine: &Engine) -> Map<String, Json> {
        match place(engine) {
            Some(p) if p.draft_id.is_empty() => {
                store::with(engine, |s| s.thread_row(&p.thread_key()).cloned()).unwrap_or_default()
            }
            _ => Map::new(),
        }
    }

    fn set_git(&self, engine: &Engine, git: Option<Git>, error: String) {
        let shared = shared(engine);
        *shared.git.borrow_mut() = git;
        *shared.git_error.borrow_mut() = error;
        emit(engine, &shared.git_changed);
    }

    /// The checkout's status, from the cluster member serving the thread's
    /// environment. It is followed again when the environment comes back
    /// online, since a member that is unreachable ends it at once with its
    /// reason ([`git_error`]).
    fn follow(&mut self, engine: &Engine, cwd: &str) {
        let environment = place(engine).map(|p| p.environment_id).unwrap_or_default();
        let online =
            !environment.is_empty() && store::with(engine, |s| s.environment_online(&environment));
        let key = if environment.is_empty() || cwd.is_empty() {
            String::new()
        } else {
            format!("{environment}\n{cwd}\n{}", if online { 1 } else { 0 })
        };
        if key == self.vcs_key {
            return;
        }
        if let Some(id) = self.vcs.take() {
            self.mc.unsubscribe(id);
        }
        self.vcs_key = key.clone();
        let shared = shared(engine);
        if shared.git.borrow().is_some() || !shared.git_error.borrow().is_empty() {
            self.set_git(engine, None, String::new());
        }
        let had_refs = !self.refs_cwd.is_empty();
        self.refs.clear();
        self.refs_total = 0;
        self.refs_next_cursor = None;
        self.refs_loading_more = false;
        self.refs_cwd.clear();
        self.refs_generation.set(self.refs_generation.get() + 1);
        self.refs_loading = false;
        if key.is_empty() {
            return;
        }
        let me = self.me.clone();
        self.vcs = Some(self.mc.subscribe(
            json!({ "type": "vcs", "environment": environment, "cwd": cwd }),
            Box::new(move |engine, frame| {
                let frame = frame.clone();
                me.run(engine, |c, engine| c.on_vcs(engine, &frame));
            }),
            None,
        ));
        if had_refs {
            self.load_refs(engine);
        }
    }

    fn on_vcs(&mut self, engine: &Engine, frame: &Map<String, Json>) {
        let t = text(frame, "t");
        if t == "error" {
            let reason = match frame.get("reason") {
                Some(Json::String(s)) => s.clone(),
                Some(Json::Null) | None => String::new(),
                Some(other) => other.to_string(),
            };
            self.set_git(engine, None, reason);
            self.publish(engine);
            return;
        }
        if t != "vcs" {
            return;
        }
        let event = frame
            .get("event")
            .and_then(Json::as_object)
            .cloned()
            .unwrap_or_default();
        let field = |key: &str| {
            event
                .get(key)
                .and_then(Json::as_object)
                .cloned()
                .unwrap_or_default()
        };
        let tag = text(&event, "_tag");
        let before = git(engine);
        let previous_ref = before
            .as_ref()
            .map(|g| text(&g.local, "refName"))
            .unwrap_or_default();
        let mut next = before.unwrap_or_default();
        match tag.as_str() {
            "snapshot" => {
                next.local = field("local");
                next.remote = field("remote");
            }
            "localUpdated" => next.local = field("local"),
            "remoteUpdated" => next.remote = field("remote"),
            _ => return,
        }
        let reference = text(&next.local, "refName");
        // A checkout on another branch changes which branch the kept lists
        // mark current, wherever the switch came from.
        if tag == "localUpdated" && !previous_ref.is_empty() && previous_ref != reference {
            let environment = place(engine).map(|p| p.environment_id).unwrap_or_default();
            forget_refs(engine, &environment);
        }
        let error = git_error(engine);
        self.set_git(engine, Some(next), error);
        if tag == "localUpdated" {
            self.follow_checkout(engine, &previous_ref, &reference);
        }
        if !self.switching && self.optimistic_branch.as_deref() == Some(reference.as_str()) {
            self.optimistic_branch = None;
        }
        self.publish(engine);
    }

    /// A thread on another machine has that machine's editors and providers.
    /// Watches `environment_id`'s config ("" for none), dropping what the
    /// last watch heard. True when that changed the watch; the caller emits.
    fn watch_config(&mut self, engine: &Engine, environment_id: &str) -> bool {
        let shared = shared(engine);
        if *shared.config_environment.borrow() == environment_id {
            return false;
        }
        if let Some(id) = self.config.take() {
            self.mc.unsubscribe(id);
        }
        *shared.config_environment.borrow_mut() = environment_id.to_owned();
        shared.config_elsewhere.borrow_mut().clear();
        if environment_id.is_empty() {
            return true;
        }
        let me = self.me.clone();
        self.config = Some(self.mc.subscribe(
            json!({ "type": "config", "environment": environment_id, "usageLimitsCommand": true }),
            Box::new(move |engine, frame| {
                let frame = frame.clone();
                me.run(engine, |c, engine| c.on_config(engine, &frame));
            }),
            None,
        ));
        true
    }

    fn on_config(&mut self, engine: &Engine, frame: &Map<String, Json>) {
        let shared = shared(engine);
        {
            let mut config = shared.config_elsewhere.borrow_mut();
            match text(frame, "t").as_str() {
                "config" => {
                    *config = frame
                        .get("config")
                        .and_then(Json::as_object)
                        .cloned()
                        .unwrap_or_default();
                }
                "config.providers" => {
                    let providers = frame.get("providers").cloned().unwrap_or(Json::Null);
                    config.insert("providers".into(), providers);
                }
                "config.settings" => {
                    let settings = frame.get("settings").cloned().unwrap_or(Json::Null);
                    config.insert("settings".into(), settings);
                }
                _ => return,
            }
        }
        let environment = shared.config_environment.borrow().clone();
        let providers = shared.config_elsewhere.borrow().get("providers").cloned();
        keep_providers(engine, &environment, providers.as_ref());
        emit(engine, &shared.config_changed);
        // Its settings resolve the project's actions.
        self.refresh(engine);
    }

    fn list_refs_input(&self, cwd: &str, cursor: Option<i64>) -> Json {
        let mut input = json!({ "cwd": cwd, "limit": 100 });
        if let Some(cursor) = cursor {
            input["cursor"] = cursor.into();
        }
        let query = ref_name(&self.query);
        if !query.is_empty() {
            input["query"] = query.into();
        }
        input
    }

    fn load_refs(&mut self, engine: &Engine) {
        let Some(here) = place(engine).filter(|p| !p.cwd().is_empty()) else {
            return;
        };
        let generation = self.refs_generation.get() + 1;
        self.refs_generation.set(generation);
        self.refs_cwd = here.cwd().to_owned();
        self.refs_loading = self.refs.is_empty();
        self.refs_live = false;
        self.refs_kept = false;
        let environment_id = here.environment_id.clone();
        let cwd = here.cwd().to_owned();
        let whole = ref_name(&self.query).is_empty();
        // The whole list kept from before, until the MC answers: never in
        // place of a search's matches.
        if whole {
            let me = self.me.clone();
            let current = self.refs_generation.clone();
            ask_cache(
                engine,
                |cache, reply| cache.load_refs(&environment_id, &cwd, reply),
                move |engine, list: Option<Map<String, Json>>| {
                    if current.get() != generation {
                        return;
                    }
                    me.run(engine, |c, engine| {
                        let Some(list) = list.filter(|_| !c.refs_live) else {
                            return;
                        };
                        c.refs_kept = true;
                        c.refs_loading = false;
                        c.refs = list
                            .get("refs")
                            .and_then(Json::as_array)
                            .cloned()
                            .unwrap_or_default();
                        c.refs_total = list
                            .get("totalCount")
                            .and_then(Json::as_i64)
                            .unwrap_or(c.refs.len() as i64);
                        c.refs_next_cursor = None;
                        c.publish(engine);
                    });
                },
            );
        }
        let me = self.me.clone();
        let current = self.refs_generation.clone();
        self.mc.call(
            &here.environment_id,
            "vcs.listRefs",
            self.list_refs_input(here.cwd(), None),
            Box::new(move |engine, result| {
                if current.get() != generation {
                    return;
                }
                me.run(engine, |c, engine| {
                    c.refs_loading = false;
                    c.refs_loading_more = false;
                    // Unanswered, the kept list still stands, or may yet arrive.
                    if result.is_err() && c.refs_kept {
                        c.publish(engine);
                        return;
                    }
                    c.refs_live = result.is_ok();
                    let answered = result.is_ok();
                    let list = result.ok().and_then(|r| r.as_object().cloned());
                    let list = list.unwrap_or_default();
                    c.refs = list
                        .get("refs")
                        .and_then(Json::as_array)
                        .cloned()
                        .unwrap_or_default();
                    c.refs_total = list
                        .get("totalCount")
                        .and_then(Json::as_i64)
                        .unwrap_or(c.refs.len() as i64);
                    c.refs_next_cursor = list.get("nextCursor").and_then(Json::as_i64);
                    // Only the whole list is kept, never a first page passing for it.
                    if answered && whole && c.refs_next_cursor.is_none() {
                        c.keep_refs(engine, &environment_id, &cwd);
                    }
                    c.publish(engine);
                });
            }),
        );
        self.publish(engine);
    }

    fn keep_refs(&self, engine: &Engine, environment_id: &str, cwd: &str) {
        if let Some(cache) = store::cache(engine) {
            let list = json!({ "refs": self.refs, "totalCount": self.refs_total });
            cache.store_refs(environment_id, cwd, object(list));
        }
    }

    /// The next page of the ref list, after the ones shown.
    fn load_more_refs(&mut self, engine: &Engine) {
        let Some(here) = place(engine).filter(|p| !p.cwd().is_empty()) else {
            return;
        };
        let Some(cursor) = self.refs_next_cursor else {
            return;
        };
        if self.refs_loading_more || self.refs_loading {
            return;
        }
        let generation = self.refs_generation.get();
        self.refs_loading_more = true;
        let me = self.me.clone();
        let current = self.refs_generation.clone();
        let environment_id = here.environment_id.clone();
        let cwd = here.cwd().to_owned();
        let whole = ref_name(&self.query).is_empty();
        self.mc.call(
            &here.environment_id,
            "vcs.listRefs",
            self.list_refs_input(here.cwd(), Some(cursor)),
            Box::new(move |engine, result| {
                // A search or another checkout started the list over.
                if current.get() != generation {
                    return;
                }
                me.run(engine, |c, engine| {
                    let answered = result.is_ok();
                    let list = result.ok().and_then(|r| r.as_object().cloned());
                    let list = list.unwrap_or_default();
                    c.refs_loading_more = false;
                    if let Some(refs) = list.get("refs").and_then(Json::as_array) {
                        c.refs.extend(refs.iter().cloned());
                    }
                    c.refs_total = list
                        .get("totalCount")
                        .and_then(Json::as_i64)
                        .unwrap_or(c.refs_total);
                    c.refs_next_cursor = list.get("nextCursor").and_then(Json::as_i64);
                    // Paged to its end, the list is whole.
                    if answered && whole && c.refs_next_cursor.is_none() {
                        c.keep_refs(engine, &environment_id, &cwd);
                    }
                    c.publish(engine);
                });
            }),
        );
    }

    /// The open thread's branch follows its checkout when the checkout it
    /// was on moves to another branch (the agent's `git switch`): a thread
    /// deliberately on another branch is left alone, as is a worktree's
    /// temporary branch.
    fn follow_checkout(&mut self, engine: &Engine, previous_ref: &str, reference: &str) {
        let Some(here) = place(engine).filter(|p| p.draft_id.is_empty()) else {
            return;
        };
        if self.switching
            || previous_ref.is_empty()
            || reference.is_empty()
            || previous_ref == reference
        {
            return;
        }
        if optional_text(&self.thread_row(engine), "branch").as_deref() != Some(previous_ref) {
            return;
        }
        if temporary_branch(reference) {
            return;
        }
        self.mc.dispatch_command(
            &here.environment_id,
            json!({
                "type": "thread.metadata.update",
                "threadId": here.thread_id,
                "branch": reference,
            }),
            Box::new(|_, _| {}),
        );
    }

    // --- What the header shows ------------------------------------------

    fn locked(&self, engine: &Engine) -> bool {
        let row = self.thread_row(engine);
        if row.is_empty() {
            return false;
        }
        let set = |key: &str| match row.get(key) {
            None | Some(Json::Null) => false,
            Some(Json::String(s)) => !s.is_empty(),
            Some(_) => true,
        };
        row.get("itemCount").and_then(Json::as_i64).unwrap_or(0) > 0
            || set("latestUserMessageAt")
            || set("latestRunId")
            || set("activeProviderThreadId")
    }

    /// BranchToolbar.logic resolveEffectiveEnvMode, with the mode picked for
    /// a server thread that has not started yet.
    fn env_mode(&self, engine: &Engine) -> String {
        let Some(here) = place(engine) else {
            return "local".into();
        };
        // A plain folder has no worktree to make, whatever the draft asked
        // for (upstream #21404).
        if !repository(engine, &here) {
            return "local".into();
        }
        if !here.draft_id.is_empty() {
            if !here.worktree_path.is_empty() {
                return "local".into();
            }
            return checkout(engine, &here.draft_id).env_mode;
        }
        if !here.worktree_path.is_empty() {
            return "worktree".into();
        }
        // The MC holds a run "preparing" only while it checks out the
        // thread's new worktree, whose path the row gets once it is done
        // (upstream #13590).
        if text(&self.thread_row(engine), "status") == "preparing" {
            return "worktree".into();
        }
        if !self.locked(engine)
            && let Some(pending) = self.pending.get(&here.thread_key())
        {
            return pending.env_mode.clone();
        }
        "local".into()
    }

    fn env_mode_changeable(&self, engine: &Engine) -> bool {
        match place(engine) {
            None => false,
            Some(here) if !repository(engine, &here) => false,
            Some(here) if !here.draft_id.is_empty() => !each_model_gets_worktree(engine),
            Some(here) => !self.locked(engine) && here.worktree_path.is_empty(),
        }
    }

    /// Whether the route's environment and the MC the shell is connected to
    /// are both on another machine: its files open here only over SSH.
    fn far_from_here(&self, engine: &Engine) -> bool {
        place(engine).is_some_and(|here| {
            !this_machine::hosts(engine, &here.environment_id)
                && !this_machine::hosts(engine, &self.mc.environment())
        })
    }

    /// The SSH name that environment advertises as most reachable. Empty: no
    /// route.
    fn ssh_host(&self, engine: &Engine) -> String {
        environment_config(engine)
            .get("remoteOpenTargets")
            .and_then(Json::as_array)
            .and_then(|targets| targets.first())
            .and_then(|target| target.get("host"))
            .and_then(Json::as_str)
            .unwrap_or_default()
            .to_owned()
    }

    fn place_label(&self, engine: &Engine) -> String {
        let Some(here) = place(engine) else {
            return String::new();
        };
        let label = text(
            &store::with(engine, |s| s.environment(&here.environment_id)),
            "label",
        );
        if label.is_empty() {
            here.environment_id
        } else {
            label
        }
    }

    fn ssh_note(&self, engine: &Engine) -> String {
        let host = self.ssh_host(engine);
        if self.far_from_here(engine) && !host.is_empty() {
            format!(
                "Opens over SSH at {host}. Needs your key on {}",
                self.place_label(engine)
            )
        } else {
            String::new()
        }
    }

    fn no_ssh_route(&self, engine: &Engine) -> String {
        if self.far_from_here(engine) && self.ssh_host(engine).is_empty() {
            format!("No SSH route to {}", self.place_label(engine))
        } else {
            String::new()
        }
    }

    fn ssh_editors(&self) -> Vec<String> {
        let path = std::env::var_os("PATH").unwrap_or_default();
        let mut cached = self.ssh_editors.borrow_mut();
        match cached.as_ref() {
            Some((seen, editors)) if *seen == path => editors.clone(),
            _ => {
                let editors = installed_ssh_editors(&path);
                *cached = Some((path, editors.clone()));
                editors
            }
        }
    }

    /// This machine's: a thread elsewhere opens in an editor here, from the
    /// folder its own MC keeps for a member, else over SSH.
    fn editors(&self, engine: &Engine) -> Vec<Json> {
        let far = self.far_from_here(engine);
        if far && self.ssh_host(engine).is_empty() {
            return Vec::new();
        }
        let available: Vec<Json> = if far {
            self.ssh_editors().into_iter().map(Json::from).collect()
        } else {
            local_config(engine)
                .get("availableEditors")
                .and_then(Json::as_array)
                .cloned()
                .unwrap_or_default()
        };
        EDITORS
            .iter()
            .filter(|(id, _)| available.iter().any(|a| a.as_str() == Some(id)))
            .map(|(id, label)| json!({ "id": id, "label": label }))
            .collect()
    }

    /// The one last opened, else the first the machine has.
    fn preferred_editor(&self, engine: &Engine, editors: &[Json]) -> String {
        let Some(first) = editors.first() else {
            return String::new();
        };
        let last = Settings::of(engine).device_value(LAST_EDITOR);
        if let Some(last) = last.as_ref().and_then(Json::as_str)
            && editors.iter().any(|e| e["id"].as_str() == Some(last))
        {
            return last.to_owned();
        }
        first["id"].as_str().unwrap_or_default().to_owned()
    }

    /// BranchToolbar.logic's environment options: this project's checkout on
    /// each machine (projects sharing its repository), the MC's own first. A
    /// draft may also move to any project on a machine without a checkout.
    fn environment_choices(&self, engine: &Engine) -> (Vec<Json>, bool) {
        let Some(here) = place(engine) else {
            return (Vec::new(), false);
        };
        let own = self.mc.environment();
        let canonical = |row: &Map<String, Json>| {
            row.get("repositoryIdentity")
                .and_then(|r| r.get("canonicalKey"))
                .and_then(Json::as_str)
                .unwrap_or_default()
                .to_owned()
        };
        let repository = canonical(&self.project_row(engine, &here));
        struct Choice {
            environment_id: String,
            key: String,
            label: String,
            primary: bool,
        }
        let mut checkouts: Vec<Choice> = Vec::new();
        let mut elsewhere: Vec<Choice> = Vec::new();
        let environments = store::with(engine, |s| {
            s.environments()
                .into_iter()
                .map(|env| {
                    let label = text(&s.environment(&env), "label");
                    let projects: Vec<Map<String, Json>> =
                        s.project_rows(&env).into_iter().cloned().collect();
                    (env, label, projects)
                })
                .collect::<Vec<_>>()
        });
        for (environment_id, label, mut projects) in environments {
            let primary = environment_id == own;
            let saved = crate::controller::with::<SavedEnvironments, _>(engine, |c, _| {
                c.label(&environment_id)
            })
            .unwrap_or_default();
            let label = machine_label(primary, &label, &saved, &environment_id);
            projects.sort_by_key(|row| text(row, "title"));
            let checkout = projects.iter().find(|row| {
                (environment_id == here.environment_id && text(row, "id") == here.project_id)
                    || (!repository.is_empty() && canonical(row) == repository)
            });
            if let Some(row) = checkout {
                checkouts.push(Choice {
                    key: format!("{environment_id}:{}", text(row, "id")),
                    environment_id: environment_id.clone(),
                    label,
                    primary,
                });
            } else if !here.draft_id.is_empty() {
                for row in &projects {
                    elsewhere.push(Choice {
                        environment_id: environment_id.clone(),
                        key: format!("{environment_id}:{}", text(row, "id")),
                        label: format!("{label} · {}", text(row, "title")),
                        primary,
                    });
                }
            }
        }
        checkouts.sort_by(|a, b| {
            b.primary
                .cmp(&a.primary)
                .then_with(|| sidebar_model::locale_compare(&a.label, &b.label))
        });
        let several = checkouts.len() + elsewhere.len() > 1;
        // A started thread stays on its machine: that is the one choice it
        // has (upstream #19900).
        if here.draft_id.is_empty() {
            checkouts.retain(|c| c.environment_id == here.environment_id);
            elsewhere.clear();
        }
        let balanced = self.auto_balanced(engine, &here);
        let current = format!("{}:{}", here.environment_id, here.project_id);
        let mut result: Vec<Json> = Vec::new();
        if self.auto_balance_offered(engine, &here) {
            result.push(json!({
                "environmentId": "",
                "key": "auto",
                "label": "Auto balance",
                "current": balanced,
            }));
        }
        result.extend(checkouts.into_iter().chain(elsewhere).map(|c| {
            json!({
                "environmentId": c.environment_id,
                "current": !balanced && c.key == current,
                "key": c.key,
                "label": c.label,
            })
        }));
        (result, several)
    }

    fn auto_balance_offered(&self, engine: &Engine, here: &Place) -> bool {
        if here.draft_id.is_empty() {
            return false;
        }
        if !clustered(engine) {
            return false;
        }
        Settings::of(engine).settings().get("loadBalancingEnabled") == Some(&Json::Bool(true))
    }

    fn auto_balanced(&self, engine: &Engine, here: &Place) -> bool {
        if !self.auto_balance_offered(engine, here) {
            return false;
        }
        if crate::controllers::composer::kept::holds_files(engine, &here.draft_id) {
            return false;
        }
        let checkout = checkout(engine, &here.draft_id);
        checkout.environment_id.is_empty()
            && !checkout.manual
            && checkout.branch.is_none()
            && checkout.worktree_path.is_none()
    }

    /// useDraftEnvironmentRouting onAutoEnvironment: refused while files
    /// are attached, since they went to the machine the draft is on.
    fn auto_balance(&mut self, engine: &Engine) {
        let Some(here) = place(engine).filter(|p| !p.draft_id.is_empty()) else {
            return;
        };
        if crate::controllers::composer::kept::holds_files(engine, &here.draft_id) {
            controller::with::<Toasts, _>(engine, |t, engine| {
                t.show(
                    engine,
                    "warning",
                    "Keep attachments on this machine",
                    "Remove attachments before choosing automatic routing, then attach them on the selected machine.",
                    None,
                    DEFAULT_TIMEOUT_MS,
                );
            });
            return;
        }
        if !self.auto_balance_offered(engine, &here) {
            return;
        }
        self.update_checkout(engine, |c| {
            c.environment_id.clear();
            c.project_id.clear();
            c.manual = false;
            c.branch = None;
            c.worktree_path = None;
        });
    }

    fn build(&self, engine: &Engine) -> Json {
        let Some(here) = place(engine) else {
            return Json::Null;
        };
        let draft = !here.draft_id.is_empty();
        let row = self.thread_row(engine);
        let project = self.project_row(engine, &here);
        let checkout = checkout(engine, &here.draft_id);
        let mode = self.env_mode(engine);
        let changeable = self.env_mode_changeable(engine);
        let previous = match self.previous_worktree(engine) {
            Some(seed) => json!({
                "label": match &seed.branch {
                    Some(branch) => format!("Previous worktree ({branch})"),
                    None => "Previous worktree".into(),
                }
            }),
            None => Json::Null,
        };

        // BranchToolbar.logic resolveBranchToolbarValue.
        let thread_branch = if draft {
            checkout.branch.clone()
        } else {
            optional_text(&row, "branch")
        };
        let git = git(engine);
        let current = current_branch(git.as_ref());
        let current = (!current.is_empty()).then_some(current);
        // A draft's new worktree is a new branch: the checkout's own pull
        // request is not its, and from origin it starts on the default branch.
        let new_worktree = draft && mode == "worktree" && here.worktree_path.is_empty();
        let mut branch = if mode == "worktree" && here.worktree_path.is_empty() {
            thread_branch
                .or_else(|| base_branch(git.as_ref(), new_worktree && checkout.start_from_origin))
        } else {
            current.or(thread_branch)
        };
        if self.optimistic_branch.is_some() {
            branch.clone_from(&self.optimistic_branch);
        }
        // A place in a Git checkout: a worktree always is, a folder until
        // its status says otherwise.
        if !repository(engine, &here) {
            branch = None;
        }

        let mut can_open_pull_request = false;
        let git_state = match &git {
            Some(git) => {
                let pr = git
                    .remote
                    .get("pr")
                    .and_then(Json::as_object)
                    .cloned()
                    .unwrap_or_default();
                let pull_request = if pr.is_empty() || new_worktree {
                    Json::Null
                } else {
                    can_open_pull_request = true;
                    json!({
                        "number": pr.get("number").and_then(Json::as_i64).unwrap_or(0),
                        "title": text(&pr, "title"),
                        "url": text(&pr, "url"),
                        "state": text(&pr, "state"),
                    })
                };
                let flag = |map: &Map<String, Json>, key: &str| {
                    map.get(key).and_then(Json::as_bool).unwrap_or(false)
                };
                let count = |key: &str| git.remote.get(key).and_then(Json::as_i64).unwrap_or(0);
                let mut state = json!({
                    "isRepo": is_repo(&git.local),
                    "hasWorkingTreeChanges": flag(&git.local, "hasWorkingTreeChanges"),
                    // How many files the working tree changes, for a count
                    // beside the mark that it does.
                    "changedFiles": git
                        .local
                        .get("workingTree")
                        .and_then(|tree| tree.get("files"))
                        .and_then(Json::as_array)
                        .map_or(0, Vec::len),
                    "aheadCount": count("aheadCount"),
                    "behindCount": count("behindCount"),
                    "hasUpstream": flag(&git.remote, "hasUpstream"),
                    "pullRequest": pull_request,
                });
                // What the counts are against, from an MC that names it.
                if let Some(name) = git.remote.get("upstreamRef") {
                    state["upstreamRef"] = name.clone();
                }
                state
            }
            None => Json::Null,
        };

        let editors = self.editors(engine);
        let project_key = format!("{}:{}", here.environment_id, here.project_id);
        let mut last_script = self
            .last_script
            .get(&project_key)
            .cloned()
            .unwrap_or_default();
        if let Some(Json::Object(last)) = Settings::of(engine).device_value(LAST_SCRIPTS)
            && let Some(value) = last.get(&project_key)
        {
            last_script = value.as_str().unwrap_or_default().to_owned();
        }
        let known = here
            .scripts
            .iter()
            .any(|s| s["id"].as_str() == Some(last_script.as_str()));

        let branches: Vec<Json> = self
            .refs
            .iter()
            .map(|r| {
                let flag = |key: &str| r[key].as_bool().unwrap_or(false);
                json!({
                    "name": r["name"].as_str().unwrap_or_default(),
                    "isRemote": flag("isRemote"),
                    "isDefault": flag("isDefault"),
                    "current": flag("current"),
                })
            })
            .collect();

        let current_workspace = if here.worktree_path.is_empty() {
            "Current checkout"
        } else {
            "Current worktree"
        };
        let each_model = each_model_gets_worktree(engine);
        let env_mode_label = if each_model {
            "New worktree"
        } else {
            match (
                changeable,
                mode == "worktree",
                here.worktree_path.is_empty(),
            ) {
                (true, true, _) => "New worktree",
                (true, false, _) => current_workspace,
                (false, true, true) => "New worktree",
                (false, _, true) => "Local checkout",
                (false, _, false) => "Worktree",
            }
        };
        let (machines, several_machines) = self.environment_choices(engine);
        // BranchToolbar.logic shouldShowEnvironmentIndicator: the project
        // is on several machines, or on one that is not this one. In a
        // cluster every thread names its machine.
        let environment_shown = several_machines
            || clustered(engine)
            || !this_machine::hosts(engine, &here.environment_id);
        let offline = !store::with(engine, |s| s.environment_online(&here.environment_id));
        json!({
            "threadKey": here.thread_key(),
            "projectTitle": nullable(&text(&project, "title")),
            "projectRoot": nullable(&here.root),
            "projectTrusted": here.trusted.unwrap_or(true),
            "threadTitle": if draft { "New thread".to_owned() } else { text(&row, "title") },
            "isDraft": draft,
            "envMode": mode,
            "envModeLabel": env_mode_label,
            "currentWorkspaceLabel": current_workspace,
            "envModeHint": if each_model { "Each model starts in its own worktree." } else { "" },
            "envModeChangeable": changeable,
            "startFromOrigin": checkout.start_from_origin,
            "branch": branch,
            "worktreePath": nullable(&here.worktree_path),
            "git": git_state,
            "canOpenPullRequest": can_open_pull_request,
            "preferredEditorId": nullable(&self.preferred_editor(engine, &editors)),
            "editors": editors,
            "openOverSsh": self.ssh_note(engine),
            "noSshRoute": self.no_ssh_route(engine),
            "revealLabel": reveal_label(&store::with(engine, |s| s.environment(&here.environment_id))),
            "scripts": here.scripts,
            "preferredScriptId": if known { Json::from(last_script) } else { Json::Null },
            "environments": machines,
            "environmentShown": environment_shown,
            "activeEnvironmentId": here.environment_id,
            // The MC serving it is out of reach (a cluster member asleep).
            "offline": offline,
            "environmentChangeable": draft && machines.len() > 1,
            "renameRequestId": self.rename_request_id,
            "branchQuery": self.query,
            "branches": branches,
            "branchesTotal": self.refs_total.max(self.refs.len() as i64),
            "branchesLoading": self.refs_loading,
            "branchSwitchPending": self.switching,
            "branchChangeable": !here.cwd().is_empty() && repository(engine, &here),
            "previousWorktree": previous,
        })
    }

    /// BranchToolbar.logic resolvePreviousWorktreeSeed: for a draft, the
    /// worktree of the project's most recently updated unarchived thread
    /// that the draft does not already point at.
    fn previous_worktree(&self, engine: &Engine) -> Option<PreviousWorktree> {
        let here = place(engine).filter(|p| !p.draft_id.is_empty())?;
        if each_model_gets_worktree(engine) {
            return None;
        }
        store::with(engine, |s| {
            let mut latest: Option<(i64, PreviousWorktree)> = None;
            for thread in s.threads().iter() {
                if thread.environment_id != here.environment_id
                    || thread.project_id != here.project_id
                    || thread.archived_at.is_some()
                {
                    continue;
                }
                let Some(row) = s.thread_row(&thread.key()) else {
                    continue;
                };
                let worktree_path = text(row, "worktreePath");
                let updated_at = sidebar_model::parse_iso(Some(&thread.updated_at));
                let Some(updated_at) = updated_at else {
                    continue;
                };
                if worktree_path.is_empty() || worktree_path == here.worktree_path {
                    continue;
                }
                if latest.as_ref().is_none_or(|(at, _)| updated_at > *at) {
                    let seed = PreviousWorktree {
                        branch: optional_text(row, "branch"),
                        worktree_path,
                    };
                    latest = Some((updated_at, seed));
                }
            }
            latest.map(|(_, seed)| seed)
        })
    }

    /// BranchToolbar's usePreviousWorktree: the draft points at the existing
    /// worktree, as picking a branch checked out there does, and the composer
    /// takes the keyboard back.
    fn use_previous_worktree(&mut self, engine: &Engine) {
        let Some(previous) = self.previous_worktree(engine) else {
            return;
        };
        let Some(here) = place(engine) else {
            return;
        };
        self.set_thread_branch(engine, &here, previous.branch, Some(previous.worktree_path));
        self.bridge
            .send_to_bricks(engine, "composer.focus", &Json::Null);
    }

    fn publish(&mut self, engine: &Engine) {
        if !self.active {
            return;
        }
        let state = self.build(engine);
        if self.published.as_ref() == Some(&state) {
            return;
        }
        self.published = Some(state.clone());
        self.bridge.publish(engine, "workspace", state);
    }

    // --- What the header does -------------------------------------------

    /// useRenameThread, for the thread `key`: the one its editor was opened
    /// on. The window may show another by now, since a snooze or an archive
    /// opens the next thread when the MC answers it. An empty key (a shell
    /// that sends the title alone) is the thread shown.
    fn rename(&mut self, engine: &Engine, key: &str, title: &str) {
        let key = if key.is_empty() {
            match place(engine) {
                Some(here) if here.draft_id.is_empty() => here.thread_key(),
                _ => return,
            }
        } else {
            store::with(engine, |s| s.located(key))
        };
        let Some((environment_id, thread_id)) = key.split_once(':') else {
            return;
        };
        let trimmed = title.trim();
        if trimmed.is_empty() {
            controller::with::<Toasts, _>(engine, |t, engine| {
                t.show(
                    engine,
                    "warning",
                    "Thread title cannot be empty",
                    "",
                    None,
                    DEFAULT_TIMEOUT_MS,
                )
            });
            return;
        }
        let row = store::with(engine, |s| s.thread_row(&key).cloned()).unwrap_or_default();
        if trimmed == text(&row, "title") {
            return;
        }
        self.mc.dispatch_command(
            environment_id,
            json!({
                "type": "thread.metadata.update",
                "threadId": thread_id,
                "title": trimmed,
            }),
            Box::new(|engine, result| {
                if let Err(error) = result {
                    toast_error(engine, "Failed to rename thread", &error);
                }
            }),
        );
    }

    /// The route's folder in `editor_id` (the preferred one when empty).
    fn open_folder(&mut self, engine: &Engine, editor_id: &str) {
        if let Some(here) = place(engine) {
            self.open_in_editor(engine, editor_id, here.cwd(), false);
        }
    }

    pub fn open_in_editor(
        &mut self,
        engine: &Engine,
        editor_id: &str,
        path: &str,
        reveal: bool,
    ) -> bool {
        let Some(here) = place(engine) else {
            return false;
        };
        if path.is_empty() {
            return false;
        }
        let far = self.far_from_here(engine);
        let host = self.ssh_host(engine);
        // A file manager has no SSH route, and without a route nothing can open it.
        if far && (reveal || host.is_empty()) {
            controller::with::<Toasts, _>(engine, |t, engine| {
                t.error(engine, FILES_ELSEWHERE, "");
            });
            return true;
        }
        let available = self.editors(engine);
        let editor = if reveal {
            "file-manager".to_owned()
        } else if editor_id.is_empty() {
            self.preferred_editor(engine, &available)
        } else {
            editor_id.to_owned()
        };
        if !available
            .iter()
            .any(|e| e["id"].as_str() == Some(editor.as_str()))
        {
            return false;
        }
        // Showing a file in its folder is not choosing an editor.
        if !reveal {
            Settings::of(engine).write_device(engine, LAST_EDITOR, editor.clone().into());
        }
        if far {
            let opened = ssh_open_url(&editor, &host, path)
                .is_some_and(|url| ljos::prelude::Platform::of(engine).open_url().open(&url));
            if !opened {
                controller::with::<Toasts, _>(engine, |t, engine| {
                    t.error(engine, "Failed to open in editor.", "");
                });
            }
        } else {
            open_here(
                engine,
                &here.environment_id,
                path,
                &editor,
                reveal,
                "Failed to open in editor.",
                None,
            );
        }
        self.publish(engine);
        true
    }

    /// `path` of the route's checkout (or absolute) in the preferred editor:
    /// a changed file from the diff or the commit review. Says so when there
    /// is no editor to open it in.
    fn open_file_in_editor(&mut self, engine: &Engine, path: &str) {
        let Some(here) = place(engine) else {
            return;
        };
        if path.is_empty() {
            return;
        }
        let cwd = here.cwd();
        let root = git(engine)
            .and_then(|git| {
                git.local
                    .get("workingTree")?
                    .get("rootPath")?
                    .as_str()
                    .map(str::to_owned)
            })
            .unwrap_or_default();
        let target = status_file_path(&root, cwd, path);
        // The same way the Files tab opens one; with no editor it says so.
        if cwd.is_empty() || !self.open_in_editor(engine, "", &target, false) {
            controller::with::<Toasts, _>(engine, |t, engine| {
                t.error(engine, "Editor opening is unavailable.", "")
            });
        }
    }

    fn ask_to_trust(&mut self, engine: &Engine, here: &Place) {
        if here.trusted != Some(false) {
            return;
        }
        let project = self.project_row(engine, here);
        if project.is_empty() {
            controller::with::<Toasts, _>(engine, |t, engine| {
                t.error(engine, "This project is not loaded yet.", "")
            });
            return;
        }
        let title = text(&project, "title");
        let environment = here.environment_id.clone();
        let project_id = here.project_id.clone();
        let mc = self.mc.clone();
        controller::with::<Menus, _>(engine, |menus, engine| {
            menus.confirm(
                engine,
                &format!("Trust {title}?"),
                "Trusting lets repository-supplied setup scripts, project actions and environment commands run. Only continue if you trust this checkout.",
                "Trust project",
                false,
                Some(Rc::new(move |_engine| {
                    mc.call(
                        &environment,
                        "projects.mutate",
                        json!({
                            "type": "project.update",
                            "projectId": project_id,
                            "trusted": true,
                        }),
                        Box::new(|engine, result| {
                            if let Err(error) = result {
                                toast_error(engine, "Failed to trust project", &error);
                            }
                        }),
                    );
                })),
                None,
            );
        });
    }

    /// In the thread's terminal drawer; the one run last is offered first
    /// next time.
    fn run_script(&mut self, engine: &Engine, here: &Place, script_id: &str) {
        if here.trusted == Some(false) {
            self.ask_to_trust(engine, here);
            return;
        }
        let ran =
            controller::with::<Terminals, _>(engine, |t, engine| t.run_script(engine, script_id));
        if ran != Some(true) {
            return;
        }
        let project_key = format!("{}:{}", here.environment_id, here.project_id);
        self.last_script
            .insert(project_key.clone(), script_id.to_owned());
        let settings = Settings::of(engine);
        let mut last = match settings.device_value(LAST_SCRIPTS) {
            Some(Json::Object(last)) => last,
            _ => Map::new(),
        };
        last.insert(project_key, script_id.into());
        settings.write_device(engine, LAST_SCRIPTS, Json::Object(last));
        self.publish(engine);
    }

    fn set_env_mode(&mut self, engine: &Engine, mode: &str) {
        // The composer asks for a worktree as it chooses a second model, and
        // its action arrives once that choice has locked the workspace: the
        // one mode several models take is still let through.
        let changeable = self.env_mode_changeable(engine)
            || (mode == "worktree" && each_model_gets_worktree(engine));
        if !changeable || (mode != "local" && mode != "worktree") {
            return;
        }
        let Some(here) = place(engine) else {
            return;
        };
        if !here.draft_id.is_empty() {
            // Choosing a new worktree starts with the setting's word on
            // origin; the base picker's switch changes it for this thread
            // alone.
            let from_origin =
                controller::with::<crate::controllers::project_actions::ProjectActions, _>(
                    engine,
                    |c, engine| c.starts_worktrees_from_origin(engine, &here.environment_id),
                )
                .unwrap_or(false);
            self.update_checkout(engine, |c| {
                let was_new = c.env_mode == "worktree" && c.worktree_path.is_none();
                c.env_mode = mode.to_owned();
                if mode != "worktree" {
                    return;
                }
                c.worktree_path = None;
                if !was_new {
                    c.start_from_origin = from_origin;
                }
            });
            return;
        }
        self.pending.entry(here.thread_key()).or_default().env_mode = mode.to_owned();
        self.publish(engine);
    }

    /// "Run on": a draft moves to that machine's checkout of the project.
    fn set_environment(&mut self, engine: &Engine, key: &str) {
        let Some(here) = place(engine).filter(|p| !p.draft_id.is_empty()) else {
            return;
        };
        let Some((environment_id, project_id)) = key.split_once(':') else {
            return;
        };
        if environment_id.is_empty() {
            return;
        }
        let known = store::with(engine, |s| {
            s.project_row(environment_id, project_id)
                .is_some_and(|r| !r.is_empty())
        });
        if !known {
            return;
        }
        if environment_id == here.environment_id && project_id == here.project_id {
            // Its own machine, picked over Auto balance: the thread stays there.
            if !checkout(engine, &here.draft_id).manual {
                self.update_checkout(engine, |c| c.manual = true);
            }
            return;
        }
        self.update_checkout(engine, |c| {
            c.environment_id = environment_id.to_owned();
            c.project_id = project_id.to_owned();
            c.manual = true;
            c.branch = None;
            c.worktree_path = None;
        });
    }

    /// useThreadBranchSelection selectBranch.
    fn select_branch(&mut self, engine: &Engine, here: &Place, name: &str) {
        if self.switching || here.cwd().is_empty() || here.root.is_empty() {
            return;
        }
        let Some(reference) = self
            .refs
            .iter()
            .rev()
            .find(|r| r["name"].as_str() == Some(name))
            .cloned()
        else {
            return;
        };
        let active_worktree = here.worktree_path.clone();
        if self.env_mode(engine) == "worktree" && active_worktree.is_empty() && !self.locked(engine)
        {
            // Picking the base of the worktree the thread will start in.
            self.set_thread_branch(engine, here, Some(name.to_owned()), None);
            return;
        }
        // Git names a checkout by its top folder, which a project in a folder
        // of its repository does not have: the project's own checkout is the
        // one whose branch is current in a list read from the project's folder.
        let ref_worktree = reference["worktreePath"].as_str().unwrap_or_default();
        if !ref_worktree.is_empty() {
            if ref_worktree == here.root {
                self.set_thread_branch(engine, here, Some(name.to_owned()), None);
            } else if self.refs_live && self.refs_cwd == here.root {
                let current = reference["current"].as_bool().unwrap_or(false);
                let worktree = (!current).then(|| ref_worktree.to_owned());
                self.set_thread_branch(engine, here, Some(name.to_owned()), worktree);
            } else {
                self.move_to_checkout(engine, here, name, ref_worktree);
            }
            return;
        }
        let is_default = reference["isDefault"].as_bool().unwrap_or(false);
        let next_worktree =
            (!active_worktree.is_empty() && !is_default).then(|| active_worktree.clone());
        let checkout_cwd = next_worktree.clone().unwrap_or_else(|| here.root.clone());
        let remote = reference["isRemote"].as_bool().unwrap_or(false);
        let local = if remote {
            local_branch_of(name)
        } else {
            name.to_owned()
        };
        let previous = self.optimistic_branch.replace(local.clone());
        self.switching = true;
        self.publish(engine);
        let environment_id = here.environment_id.clone();
        let thread_key = here.thread_key();
        let me = self.me.clone();
        self.mc.call(
            &here.environment_id,
            "vcs.switchRef",
            json!({ "cwd": checkout_cwd, "refName": name }),
            Box::new(move |engine, result| {
                me.run(engine, |c, engine| {
                    c.switching = false;
                    // The lists kept mark another branch current now.
                    if result.is_ok() {
                        forget_refs(engine, &environment_id);
                    }
                    let now = place(engine).filter(|p| p.thread_key() == thread_key);
                    match result {
                        Err(error) => {
                            if now.is_some() {
                                c.optimistic_branch = previous;
                            }
                            toast_error(engine, "Failed to switch ref.", &error);
                        }
                        Ok(result) => {
                            if let Some(now) = &now {
                                let switched = result["refName"].as_str();
                                let branch = match switched {
                                    Some(switched) if remote => switched.to_owned(),
                                    _ => local,
                                };
                                c.optimistic_branch = Some(branch.clone());
                                c.set_thread_branch(engine, now, Some(branch), next_worktree);
                            }
                        }
                    }
                    if now.is_some() {
                        c.load_refs(engine);
                    }
                    c.publish(engine);
                });
            }),
        );
    }

    /// Moves the thread to the checkout at `path`, which has the branch
    /// `name`: the project's own folder when the branch is current there. The
    /// list shown is of the thread's worktree, so the project's folder is asked.
    fn move_to_checkout(&mut self, engine: &Engine, here: &Place, name: &str, path: &str) {
        self.switching = true;
        self.publish(engine);
        let thread_key = here.thread_key();
        let (name, path) = (name.to_owned(), path.to_owned());
        let me = self.me.clone();
        self.mc.call(
            &here.environment_id,
            "vcs.listRefs",
            json!({ "cwd": here.root, "limit": 100, "query": name }),
            Box::new(move |engine, result| {
                me.run(engine, |c, engine| {
                    c.switching = false;
                    let now = place(engine).filter(|p| p.thread_key() == thread_key);
                    match (result, now) {
                        (Err(error), _) => toast_error(engine, "Failed to switch ref.", &error),
                        (Ok(list), Some(now)) => {
                            let current = list["refs"].as_array().is_some_and(|refs| {
                                refs.iter().any(|r| {
                                    r["name"].as_str() == Some(name.as_str())
                                        && r["current"] == true
                                })
                            });
                            let worktree = (!current).then_some(path);
                            c.set_thread_branch(engine, &now, Some(name), worktree);
                        }
                        (Ok(_), None) => {}
                    }
                    c.publish(engine);
                });
            }),
        );
    }

    /// useThreadBranchSelection createRef.
    fn create_branch(&mut self, engine: &Engine, here: &Place, raw: &str) {
        let name = ref_name(raw);
        let cwd = here.cwd().to_owned();
        if name.is_empty() || cwd.is_empty() || self.switching {
            return;
        }
        let worktree = (!here.worktree_path.is_empty()).then(|| here.worktree_path.clone());
        let previous = self.optimistic_branch.replace(name.clone());
        self.switching = true;
        self.publish(engine);
        let environment_id = here.environment_id.clone();
        let thread_key = here.thread_key();
        let me = self.me.clone();
        self.mc.call(
            &here.environment_id,
            "vcs.createRef",
            json!({ "cwd": cwd, "refName": name, "switchRef": true }),
            Box::new(move |engine, result| {
                me.run(engine, |c, engine| {
                    c.switching = false;
                    // Branches are the repository's: every list kept of it, a
                    // worktree's too, lacks the new one.
                    if result.is_ok() {
                        forget_refs(engine, &environment_id);
                    }
                    let now = place(engine).filter(|p| p.thread_key() == thread_key);
                    match result {
                        Err(error) => {
                            if now.is_some() {
                                c.optimistic_branch = previous;
                            }
                            toast_error(engine, "Failed to create and switch ref.", &error);
                        }
                        Ok(result) => {
                            if let Some(now) = &now {
                                let created =
                                    result["refName"].as_str().map_or(name, str::to_owned);
                                c.optimistic_branch = Some(created.clone());
                                c.query.clear();
                                c.set_thread_branch(engine, now, Some(created), worktree);
                            }
                        }
                    }
                    if now.is_some() {
                        c.load_refs(engine);
                    }
                    c.publish(engine);
                });
            }),
        );
    }

    /// useThreadBranchSelection setThreadBranch: a server thread's metadata
    /// (its live session stopped when the checkout moves), or the draft's
    /// checkout.
    fn set_thread_branch(
        &mut self,
        engine: &Engine,
        here: &Place,
        branch: Option<String>,
        worktree_path: Option<String>,
    ) {
        let active_worktree = (!here.worktree_path.is_empty()).then(|| here.worktree_path.clone());
        if here.draft_id.is_empty() {
            let row = self.thread_row(engine);
            let session = optional_text(&row, "activeProviderThreadId");
            if session.is_some() && worktree_path != active_worktree {
                self.mc.dispatch_command(
                    &here.environment_id,
                    json!({
                        "type": "provider-session.detach",
                        "threadId": here.thread_id,
                        "reason": "client-requested",
                    }),
                    Box::new(|_, _| {}),
                );
            }
            self.mc.dispatch_command(
                &here.environment_id,
                json!({
                    "type": "thread.metadata.update",
                    "threadId": here.thread_id,
                    "branch": branch,
                    "worktreePath": worktree_path,
                }),
                Box::new(|_, _| {}),
            );
            return;
        }
        // BranchToolbar.logic resolveDraftEnvModeAfterBranchChange.
        let mode = if worktree_path.is_some()
            || (self.env_mode(engine) == "worktree" && active_worktree.is_none())
        {
            "worktree"
        } else {
            "local"
        };
        self.update_checkout(engine, |c| {
            c.branch = branch;
            c.worktree_path = worktree_path;
            c.env_mode = mode.to_owned();
        });
    }

    /// The shown draft's checkout, edited.
    fn update_checkout(&mut self, engine: &Engine, edit: impl FnOnce(&mut Checkout)) {
        let Some(here) = place(engine) else {
            return;
        };
        {
            let shared = shared(engine);
            let mut checkouts = shared.checkouts.borrow_mut();
            edit(checkouts.entry(here.draft_id).or_default());
        }
        self.refresh(engine);
    }

    fn refresh_git(&mut self, engine: &Engine) {
        let Some(here) = place(engine) else {
            return;
        };
        if self.vcs_key.is_empty() {
            return;
        }
        self.mc.call(
            &here.environment_id,
            "vcs.refreshStatus",
            json!({ "cwd": here.cwd() }),
            Box::new(|_, _| {}),
        );
    }

    /// The checkout's pull request, in the browser.
    fn open_pull_request(&mut self, engine: &Engine) {
        let url = git(engine)
            .and_then(|g| {
                g.remote
                    .get("pr")
                    .and_then(|pr| pr["url"].as_str().map(str::to_owned))
            })
            .unwrap_or_default();
        if !url.is_empty() {
            self.bridge.open_external(engine, &url);
        }
    }
}

fn toast_error(engine: &Engine, title: &str, error: &McError) {
    controller::with::<Toasts, _>(engine, |t, engine| t.error(engine, title, &error.message));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_new_ref_name_joins_whitespace_runs_with_dashes() {
        assert_eq!(ref_name("  my   new\tbranch "), "my-new-branch");
        assert_eq!(ref_name("   "), "");
    }

    #[test]
    fn a_remote_ref_names_its_local_branch_after_the_remote() {
        assert_eq!(local_branch_of("origin/feature/x"), "feature/x");
        assert_eq!(local_branch_of("main"), "main");
        assert_eq!(local_branch_of("/x"), "/x");
        assert_eq!(local_branch_of("origin/"), "origin/");
    }

    #[test]
    fn a_generic_machine_name_reads_this_device() {
        assert_eq!(machine_label(true, "", "", "env"), "This device");
        assert_eq!(
            machine_label(true, " Local Environment ", "", "env"),
            "This device"
        );
        assert_eq!(machine_label(true, " studio ", "Work Mac", "env"), "studio");
        assert_eq!(
            machine_label(true, "local", " Work Mac ", "env"),
            "Work Mac"
        );
        assert_eq!(machine_label(false, "", "Rack", "env"), "Rack");
        assert_eq!(machine_label(false, "local", "Rack", "env"), "local");
        assert_eq!(machine_label(false, "", "", "env"), "env");
    }

    #[test]
    fn worktree_temporary_branches_are_recognised() {
        assert!(temporary_branch("hal-c2/0123abcd"));
        assert!(temporary_branch(
            " HAL-C2/0123abcd-0123-4abc-8def-0123456789ab "
        ));
        assert!(!temporary_branch(
            "hal-c2/0123abcd-0123-5abc-8def-0123456789ab"
        ));
        assert!(!temporary_branch("hal-c2/feature"));
        assert!(!temporary_branch("feature/0123abcd"));
    }
}
