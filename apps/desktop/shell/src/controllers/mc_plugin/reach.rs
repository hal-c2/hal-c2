//! Which machines a plugin's code may reach: the ones that served it.
//!
//! Every page, slot part and settings part runs in the shell's one engine,
//! where `McPlugins` takes any environment and a page can get at any object,
//! so what a caller says of itself (its `PluginContext`, its environments) is
//! worth nothing. What it cannot choose is the file its code came from: the
//! script stack at the call names it, the files of one set are kept under
//! their digest (see `files`), and [`Reach`] says which machines serve that
//! digest now. The innermost file that is not a relay's (`PluginContext`) is
//! the caller. Code with no file to its name (`eval`, `createQmlObject` in a
//! plugin's file, a native function handed to a timer or a signal) is refused.
//!
//! This is not a sandbox. A page can still run another page's functions, and
//! what those ask is theirs to ask; only an engine for each set of files would
//! end that.

use std::cell::RefCell;
use std::collections::{BTreeSet, HashMap};
use std::path::{Path, PathBuf};

use ljos::prelude::{Engine, Value};

use super::cache_dir;
use crate::bridge::percent_decode;

/// The script frames one look can tell; the engine keeps no more. The look's own script
/// asks for as many (`limit.set`): change both together.
const DEEPEST: i32 = 64;

/// The machines a set of files is served by now, and whose files they are.
#[derive(Debug, Default, PartialEq)]
pub(super) struct Served {
    pub plugin: String,
    pub environments: BTreeSet<String>,
}

#[derive(Default)]
pub(super) struct Reach {
    /// Digest → who serves it.
    served: RefCell<HashMap<String, Served>>,
    /// The script function [`LOOK`] makes.
    look: RefCell<Option<Value>>,
}

/// What a UI part asks for.
#[derive(Clone, Copy, PartialEq)]
pub(super) enum Ask {
    Call,
    Watch,
    SaveSettings,
    /// The shell's own settings form saves.
    SaveForm,
}

/// Whose code is asking.
#[derive(Debug, PartialEq)]
pub(super) enum Caller {
    /// The shell's own, or the user's QML.
    Own,
    /// A plugin's: the digest of its files.
    Plugin(String),
}

impl Reach {
    pub fn set(&self, served: HashMap<String, Served>) {
        *self.served.borrow_mut() = served;
    }

    pub fn reaches(&self, digest: &str, environment: &str) -> bool {
        self.served
            .borrow()
            .get(digest)
            .is_some_and(|served| served.environments.contains(environment))
    }

    /// Gets the look ready, before any plugin's code has run and could have
    /// changed what script it is made with.
    pub fn prepare(&self, engine: &Engine) {
        if self.look.borrow().is_some() {
            return;
        }
        match engine.eval_js(LOOK) {
            Ok(look) => *self.look.borrow_mut() = Some(look),
            Err(error) => engine.warn(format!("plugins cannot reach their MC parts: {error}")),
        }
    }

    /// Who asks `ask` of plugin `id` on `environment`, or why they may not.
    pub fn check(
        &self,
        engine: &Engine,
        ask: Ask,
        environment: &str,
        id: &str,
    ) -> Result<Caller, String> {
        self.prepare(engine);
        let caller = self
            .frames(engine)
            .ok_or("what asks could not be told".to_owned())
            .and_then(|frames| caller(&frames, ask, &root(engine)))
            .map_err(|why| format!("{id} on {environment} cannot be reached: {why}"))?;
        let Caller::Plugin(digest) = &caller else {
            return Ok(caller);
        };
        let served = self.served.borrow();
        let theirs = served.get(digest);
        if theirs
            .is_some_and(|served| served.plugin == id && served.environments.contains(environment))
        {
            return Ok(caller);
        }
        Err(format!(
            "{id} on {environment} cannot be reached: this code is not what that machine serves for it"
        ))
    }

    /// The script frames of the call being made, innermost first.
    fn frames(&self, engine: &Engine) -> Option<Vec<Frame>> {
        let look = self.look.borrow().clone()?;
        let number = |value: Value| match value {
            Value::Int(n) => Some(n),
            Value::Real(n) => Some(n as i32),
            _ => None,
        };
        let count = number(engine.try_call_js(&look, &[]).ok()?)?;
        (0..count)
            .map(
                |at| match engine.try_call_js(&look, &[Value::Int(at)]).ok()? {
                    Value::String(name) | Value::Url(name) => Some(Frame::File(name.to_string())),
                    other => number(other).map(|_| Frame::Native),
                },
            )
            .collect::<Option<Vec<Frame>>>()
            .filter(|frames| frames.len() as i32 == count)
    }
}

/// Makes the function that tells the script stack: called with nothing it
/// looks, and says how many frames there are below its own (-1 when it could
/// not look); called with a number it says that frame's file, or 0 for a
/// native function's. Everything it uses is taken here, once, so that a page
/// that replaces `Error`, its hooks or a prototype's methods is still seen,
/// and the page's own hooks are put back.
const LOOK: &str = r#"(() => {
    const E = Error;
    const apply = Reflect.apply;
    const hook = Object.getOwnPropertyDescriptor(E, "prepareStackTrace");
    const limit = Object.getOwnPropertyDescriptor(E, "stackTraceLimit");
    const frames = Object.create(null);
    let count = -1;
    let isNative = null;
    let getFileName = null;
    const collect = (error, sites) => {
        const found = sites.length;
        if (isNative === null) {
            isNative = sites[0].isNative;
            getFileName = sites[0].getFileName;
        }
        for (let i = 1; i < found; i++) {
            const name = apply(isNative, sites[i], []) ? 0 : apply(getFileName, sites[i], []);
            frames[i - 1] = name === null || name === undefined ? "<unnamed>" : name;
        }
        count = found - 1;
        return "";
    };
    const look = () => {
        const theirs = apply(hook.get, E, []);
        const deep = apply(limit.get, E, []);
        count = -1;
        apply(hook.set, E, [collect]);
        apply(limit.set, E, [64]);
        try {
            new E("");
        } finally {
            apply(hook.set, E, [theirs]);
            apply(limit.set, E, [deep]);
        }
        return count;
    };
    look();
    return at => at === undefined ? look() : frames[at];
})()"#;

#[derive(Debug, PartialEq)]
enum Frame {
    Native,
    File(String),
}

/// Where the plugins' files are, as the filesystem names it.
fn root(engine: &Engine) -> PathBuf {
    let dir = cache_dir(engine);
    dir.canonicalize().unwrap_or(dir)
}

/// Whose code a file is.
#[derive(PartialEq)]
enum Whose {
    Own,
    /// The shell's, passing on what another asks.
    Relay,
    Plugin(String),
}

fn whose(name: &str, root: &Path) -> Result<Whose, String> {
    let unnamed = || {
        "code made from text cannot ask; call a function of the plugin's own file instead"
            .to_owned()
    };
    // `Qt.createQmlObject`'s texts, and `eval`'s.
    if name.contains("?text=") || name.starts_with('<') {
        return Err(unnamed());
    }
    // A reload adds `?generation=N`.
    let name = name.split('?').next().unwrap_or_default();
    let relay = |name: &str| {
        let name = name.strip_suffix(".js").unwrap_or(name);
        ["PluginContext.qml", "PluginChannel.qml"]
            .iter()
            .any(|relay| {
                name.strip_suffix(relay)
                    .is_some_and(|dir| dir.ends_with("HalC2/Bricks/"))
            })
    };
    let own = |name: &str| {
        if relay(name) {
            Whose::Relay
        } else {
            Whose::Own
        }
    };
    // What the shell was built with has a name and no place on disk.
    if name.starts_with("HalC2/") || !name.contains('/') {
        return Ok(own(name));
    }
    // A place on disk can be named many ways (escaped, `..`, a link, another
    // case), so it is the file's own that counts.
    let path = percent_decode(name.strip_prefix("file://").unwrap_or(name));
    let path = if cfg!(windows) {
        path.trim_start_matches('/').to_owned()
    } else {
        format!("/{}", path.trim_start_matches('/'))
    };
    // A component's script is named `.qml.js` whichever dialect it is written
    // in, and a `.ljos` file is loaded in the place of a `.qml` one.
    let files = match path.strip_suffix(".qml.js") {
        Some(component) => vec![format!("{component}.ljos"), format!("{component}.qml")],
        None => vec![path],
    };
    let file = files
        .iter()
        .find_map(|file| Path::new(file).canonicalize().ok())
        .ok_or_else(|| format!("{name} is not a file"))?;
    let Ok(kept) = file.strip_prefix(root) else {
        return Ok(own(name));
    };
    let digest = kept
        .components()
        .next()
        .map(|it| it.as_os_str().to_string_lossy());
    Ok(Whose::Plugin(digest.unwrap_or_default().into_owned()))
}

/// Who makes the call the script `frames` are of, innermost first.
fn caller(frames: &[Frame], ask: Ask, root: &Path) -> Result<Caller, String> {
    // The shell is compiled: its own call has no script under it at all. Only
    // its settings form makes one; anything else reached that way was handed
    // on by a page.
    if frames.is_empty() {
        return if ask == Ask::SaveForm {
            Ok(Caller::Own)
        } else {
            Err("what asks could not be told".into())
        };
    }
    let mut own = false;
    for frame in frames {
        let Frame::File(name) = frame else { continue };
        // The engine's glue around a call.
        if name == "eval_script" {
            continue;
        }
        match whose(name, root)? {
            Whose::Relay => {}
            // The innermost file asks: a page can make the shell show another
            // plugin's page, which asks for itself while the first waits.
            Whose::Plugin(digest) if !own => return Ok(Caller::Plugin(digest)),
            Whose::Plugin(_) => {
                return Err("a plugin's code cannot ask through the shell's".into());
            }
            Whose::Own => own = true,
        }
    }
    if own && (frames.len() as i32) < DEEPEST - 1 {
        Ok(Caller::Own)
    } else {
        Err("what asks could not be told".into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn file(name: impl Into<String>) -> Frame {
        Frame::File(name.into())
    }

    #[test]
    fn the_innermost_file_that_is_not_a_relay_asks() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap().join("mc-plugins");
        let ours = root.join("aa/p/ui");
        std::fs::create_dir_all(&ours).unwrap();
        std::fs::write(ours.join("Page.qml"), "").unwrap();
        std::fs::write(ours.join("PluginContext.qml"), "").unwrap();
        std::fs::write(ours.join("Header.ljos"), "").unwrap();
        let mine = dir.path().canonicalize().unwrap().join("mine.qml");
        std::fs::write(&mine, "").unwrap();
        let bare = |path: &Path| path.to_string_lossy().trim_start_matches('/').to_owned();
        let page = format!("{}.js", bare(&ours.join("Page.qml")));
        let user = format!("{}.js", bare(&mine));
        let header = format!("{}.qml.js", bare(&ours.join("Header")));
        let relay = "HalC2/Bricks/PluginContext.qml.js";
        let plugin = || Ok(Caller::Plugin("aa".to_owned()));
        let ask = |frames: &[Frame]| caller(frames, Ask::Call, &root);

        assert_eq!(ask(&[file(relay), file(&page)]), plugin());
        assert_eq!(ask(&[file(relay), file(&header)]), plugin());
        assert_eq!(ask(&[file(&page), file(&user)]), plugin());
        assert_eq!(
            ask(&[Frame::Native, file("eval_script"), file(&page)]),
            plugin()
        );
        for named in [
            format!("{page}?generation=2"),
            format!("file:///{page}"),
            page.replace("/aa/", "/%61a/"),
            page.replace("/aa/", "/bb/../aa/./"),
        ] {
            // `bb` is not there, so that name leads nowhere.
            let got = ask(&[file(named.clone())]);
            assert!(
                got == plugin() || (named.contains("bb") && got.is_err()),
                "{named}: {got:?}"
            );
        }
        assert_eq!(ask(&[file(&user)]), Ok(Caller::Own));
        assert_eq!(ask(&[file("Main.qml.js")]), Ok(Caller::Own));
        for refused in [
            vec![],
            vec![Frame::Native],
            vec![file(relay)],
            vec![file("eval_script")],
            vec![file("<input>"), file(&page)],
            vec![file(format!("{page}?text=4")), file(&page)],
            vec![file("HalC2/Bricks/PluginSettings.qml.js?text=1")],
            vec![file(&user), file(&page)],
            vec![
                file("HalC2/Bricks/PluginSettings.qml.js"),
                Frame::Native,
                file(&page),
            ],
            vec![file(format!("{page}.gone"))],
            (0..63).map(|_| file(&user)).collect(),
        ] {
            assert!(ask(&refused).is_err(), "{refused:?}");
        }
        assert_eq!(caller(&[], Ask::SaveForm, &root), Ok(Caller::Own));
        assert!(caller(&[Frame::Native], Ask::SaveForm, &root).is_err());
        assert!(caller(&[], Ask::SaveSettings, &root).is_err());
    }
}
