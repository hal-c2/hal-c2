//! `--audit` of a shell's binary: Ljós's design audit (`ljos audit`, which
//! cannot load the bricks: they need HalC2.Shell's native types) of the scene
//! a picture would draw, and the busy MC of `--load` ([`loaded`]) that
//! scene is under. The desktop's and the phone's shells both run it.

use std::cell::RefCell;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::Arc;

use ljos::ljos_engine::{FaultReport, fault_kind};
use ljos::prelude::Engine;
use ljos::render::Picture;
use ljos::{App, ObjectId, ShellConfig};
use ljos_runtime::{Fault, JsErrorInfo};

mod day;
pub mod loaded;

/// `--audit` and the options only it reads.
pub struct Audit {
    pub on: bool,
    matrix: ljos_audit::Matrix,
    rules: Vec<String>,
    /// A phone's rules (`--touch`): what a finger needs, rather than a pointer.
    pub touch: bool,
    act: bool,
    json: bool,
    allow: Option<PathBuf>,
    /// The config dir: a finding in a file of it is reported by that file's
    /// path. The shell loads it over the pack, as `file:///shell.qml`.
    pub config_dir: Option<PathBuf>,
}

impl Default for Audit {
    fn default() -> Audit {
        Audit {
            on: false,
            matrix: ljos_audit::Matrix::Current,
            rules: Vec::new(),
            touch: false,
            act: true,
            json: false,
            allow: None,
            config_dir: None,
        }
    }
}

impl Audit {
    /// An audit by a phone's rules unless told otherwise.
    pub fn touch() -> Audit {
        Audit {
            touch: true,
            ..Audit::default()
        }
    }

    /// Takes the command line's `name`, reading its value with `value`;
    /// false when it is not one of the audit's options.
    pub fn option(
        &mut self,
        name: &str,
        value: &mut dyn FnMut() -> Result<String, String>,
    ) -> Result<bool, String> {
        match name {
            "--audit" => self.on = true,
            "--matrix" => {
                let v = value()?;
                self.matrix = v.parse().map_err(|e| format!("--matrix {v}: {e}"))?;
            }
            "--rules" => self
                .rules
                .extend(value()?.split(',').map(str::trim).map(str::to_owned)),
            "--act" => {
                self.act = match value()?.as_str() {
                    "true" => true,
                    "false" => false,
                    v => return Err(format!("--act takes true or false, not {v:?}")),
                }
            }
            "--json" => self.json = true,
            "--allow" => self.allow = Some(value()?.into()),
            _ => return Ok(false),
        }
        Ok(true)
    }

    /// Has the audit see what the turns do, when there is one: before the first
    /// turn the shell's QML runs.
    pub fn watch(&self, engine: &Engine) {
        if self.on {
            ljos_audit::watch(engine);
        }
    }

    /// What the audit finds in `root` as `picture` would draw it, for
    /// [`run_headless`] to judge and print. [`Audit::watch`] goes before.
    pub fn report(
        &self,
        engine: &Engine,
        picture: &Picture,
        root: ObjectId,
    ) -> Result<Audited, String> {
        // A harness that does not load would pass as the built-in shell.
        if let Some(e) = user_files_failed(engine) {
            return Err(e);
        }
        let allow = match &self.allow {
            Some(file) => Allowed::read(file)?,
            None => Allowed::default(),
        };
        let mut options = if self.touch {
            ljos_audit::Options::mobile()
        } else {
            ljos_audit::Options::desktop()
        };
        options.matrix = self.matrix.clone();
        options.act = self.act;
        // The health checks that let time pass run on the picture's clock.
        options.clock = picture.clock().into();
        let options = options.only(&self.rules).map_err(|e| e.to_string())?;
        let mut before = None;
        let mut scene = picture
            .scene_seen(engine, root, |e, s| {
                before = Some(Arc::new(ljos_audit::Placement::of(e, s)));
            })
            .map_err(|e| e.to_string())?;
        let options = ljos_audit::Options { before, ..options };
        Ok(Audited {
            report: ljos_audit::audit(engine, &mut scene, picture.now(), &options),
            allow,
            json: self.json,
            config_dir: self.config_dir.clone(),
        })
    }
}

/// An audit's findings before `--allow` is held against them.
pub struct Audited {
    report: ljos_audit::Report,
    allow: Allowed,
    json: bool,
    config_dir: Option<PathBuf>,
}

impl Audited {
    /// Prints the report, with the places of all of the run's `faults`; true
    /// when it has an error `--allow` does not name.
    fn judge(self, faults: &[FaultReport]) -> bool {
        use ljos_audit::Severity;
        let Audited {
            mut report,
            allow,
            json,
            config_dir,
        } = self;
        place_early_faults(&mut report.findings, faults);
        let checkout = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../..")
            .canonicalize()
            .unwrap_or_default();
        let named = |text: &str| {
            let text = with_plugin_files(text, &checkout);
            match &config_dir {
                Some(dir) => with_user_files(&text, dir),
                None => text,
            }
        };
        for f in &mut report.findings {
            f.place = f.place.take().map(|p| named(&p));
            f.message = named(&f.message);
        }
        // What `--allow` names is said apart, so the report shows what it hides.
        let (allowed, findings): (Vec<_>, Vec<_>) = std::mem::take(&mut report.findings)
            .into_iter()
            .partition(|f| f.severity() == Severity::Error && allow.which(f).is_some());
        report.findings = findings;
        if json {
            let mut json = report.json();
            json["allowed"] = allowed.iter().map(ljos_audit::Finding::json).collect();
            println!("{json}");
        } else {
            // Places from the checkout's root.
            let checkout = format!("file://{}", checkout.display());
            print!("{}", report.by_rule(&checkout));
            // How many each line let through; `--json` lists them.
            let mut counts = vec![0; allow.0.len()];
            for i in allowed.iter().filter_map(|f| allow.which(f)) {
                counts[i] += 1;
            }
            for ((rule, path), n) in allow.0.iter().zip(counts).filter(|(_, n)| *n > 0) {
                println!("allowed: {n} {rule} {path}");
            }
            let points: Vec<String> = report.points.iter().map(ToString::to_string).collect();
            println!(
                "{} error(s), {} warning(s), {} hint(s), {} allowed, at {} point(s): {}",
                report.count(Severity::Error),
                report.count(Severity::Warning),
                report.count(Severity::Hint),
                allowed.len(),
                points.len(),
                points.join("; ")
            );
        }
        report.count(Severity::Error) > 0
    }
}

/// The engine keeps its latest faults only, so of a run with more the audit
/// has one finding that says how many came before those and not where, which
/// `--allow` cannot name. Has the audit's faults said again from `faults`, all
/// of the run's: a finding for each kind and place, as the audit makes them.
fn place_early_faults(findings: &mut Vec<ljos_audit::Finding>, faults: &[FaultReport]) {
    let Some(early) = findings
        .iter()
        .find(|f| f.code == "health-fault" && f.message.contains(" more faults came before "))
        .cloned()
    else {
        return;
    };
    let mut places: Vec<(&FaultReport, ljos_audit::Finding, usize)> = Vec::new();
    for report in faults {
        let place = match (&report.fault, &report.file) {
            (
                Fault::JsException(JsErrorInfo {
                    file: Some(file),
                    line,
                    column,
                    ..
                }),
                _,
            ) => Some(format!("{file}:{line}:{column}")),
            (_, file) => file
                .as_ref()
                .map(|file| format!("{file}:{}:0", report.line)),
        };
        let measured = Some(fault_kind(&report.fault).to_owned());
        match places
            .iter_mut()
            .find(|(_, f, _)| f.place == place && f.measured == measured)
        {
            Some((_, _, times)) => *times += 1,
            None => {
                let finding = ljos_audit::Finding {
                    place,
                    measured,
                    ..early.clone()
                };
                places.push((report, finding, 1));
            }
        }
    }
    findings.retain(|f| f.code != "health-fault");
    findings.extend(places.into_iter().map(|(report, mut finding, times)| {
        let who = match &report.origin_name {
            Some(name) => format!(" in {name}"),
            None => String::new(),
        };
        let times = match times {
            1 => String::new(),
            n => format!(" ({n} times)"),
        };
        finding.message = format!("The application faulted{who}{times}: {}", report.fault);
        finding
    }));
}

/// What [`run_headless`]'s work came to.
pub enum Outcome {
    /// Done, with what the run answers.
    Done(bool),
    /// An audit, which answers whether it found an error.
    Audited(Box<Audited>),
}

/// Runs `work` in Ljós's headless shell, the one run without a window that
/// lays the user's files over the pack (`App::user_qml`, as the window's
/// does). An engine from `build_engine` applies none of them, so a picture of
/// one would be of the built-in shell whatever `<config>` holds, and without
/// the plugin pages McPlugin fetches into the cache. The work is done in the
/// setup, before the shell's first pass, and the run quits as that pass ends.
/// `work` says what the run came to, and the root it shows.
pub fn run_headless(
    app: App,
    config: ShellConfig,
    work: impl FnOnce(&Engine) -> Result<(Outcome, ObjectId), String> + 'static,
) -> Result<bool, String> {
    enum Message {}
    let app = app
        .shell_config(config)
        .on_message(|_: &Engine, _: Message| {});
    let done: Rc<RefCell<Option<Result<bool, String>>>> = Rc::default();
    let kept = done.clone();
    let setup = move |setup: &mut ljos::Setup<'_, Message>| {
        let engine = Engine::clone(setup.engine());
        let (worked, faults) = engine.noting_faults(|| work(&engine));
        match worked {
            Ok((outcome, root)) => {
                let answer = match outcome {
                    Outcome::Done(answer) => answer,
                    Outcome::Audited(audited) => audited.judge(&faults),
                };
                *kept.borrow_mut() = Some(Ok(answer));
                engine.request_quit();
                Ok(root)
            }
            Err(e) => {
                *kept.borrow_mut() = Some(Err(e.clone()));
                Err(e.into())
            }
        }
    };
    let ran = app.run_headless_with(setup);
    let done = done.borrow_mut().take();
    match (ran, done) {
        (_, Some(Err(e))) => Err(e),
        (Err(e), _) => Err(e.to_string()),
        (Ok(()), Some(done)) => done,
        (Ok(()), None) => Err("the shell did not run".into()),
    }
}

/// Why the config dir's QML is not what the shell shows, if it is not.
pub fn user_files_failed(engine: &Engine) -> Option<String> {
    crate::runtime::user_shell_failed(engine)
        .map(|e| format!("the config dir's QML did not load: {e}"))
}

/// `text` with each file of a plugin's running copy (`mc-plugins/ENVIRONMENT/
/// PLUGIN/VERSION/running/FILE` in the cache) as the checkout's
/// `plugins/PLUGIN/FILE` it was copied from, where there is one.
fn with_plugin_files(text: &str, checkout: &Path) -> String {
    let mut parts = text.split("file://");
    let mut named = parts.next().unwrap_or_default().to_owned();
    for part in parts {
        named.push_str("file://");
        let name = part.split(':').next().unwrap_or_default();
        let source = name.split_once("/mc-plugins/").and_then(|(_, at)| {
            let mut at = at.splitn(5, '/').skip(1);
            let (plugin, running, file) = (at.next()?, at.nth(1)?, at.next()?);
            let source = checkout.join("plugins").join(plugin).join(file);
            (running == "running" && source.is_file()).then_some(source)
        });
        match source {
            Some(source) => {
                named.push_str(&source.to_string_lossy());
                named.push_str(&part[name.len()..]);
            }
            None => named.push_str(part),
        }
    }
    named
}

/// `text` with each `file:///NAME` of a file `dir` holds under its own path.
fn with_user_files(text: &str, dir: &Path) -> String {
    let mut parts = text.split("file:///");
    let mut named = parts.next().unwrap_or_default().to_owned();
    for part in parts {
        let name = part.split(':').next().unwrap_or_default();
        let file = dir.join(name);
        named.push_str("file://");
        if !name.is_empty() && file.is_file() {
            named.push_str(&file.to_string_lossy());
            named.push_str(&part[name.len()..]);
        } else {
            named.push('/');
            named.push_str(part);
        }
    }
    named
}

/// `--allow`'s lines: a rule and the end of a QML file's path, optionally
/// with a line (`Bricks/DefaultLayout.qml:144`). Each error of that rule at
/// that place, or whose message names it, is let through.
#[derive(Default)]
struct Allowed(Vec<(String, String)>);

impl Allowed {
    fn read(file: &Path) -> Result<Allowed, String> {
        let text = std::fs::read_to_string(file).map_err(|e| format!("{}: {e}", file.display()))?;
        Allowed::parse(&text).map_err(|n| format!("{}:{n}: not `RULE PATH`", file.display()))
    }

    /// The lines of `text`, or the number of the first that is not `RULE PATH`.
    fn parse(text: &str) -> Result<Allowed, usize> {
        let mut lines = Vec::new();
        for (n, line) in text.lines().enumerate() {
            let line = line.split('#').next().unwrap_or("").trim();
            if line.is_empty() {
                continue;
            }
            let mut words = line.split_whitespace();
            match (words.next(), words.next(), words.next()) {
                (Some(rule), Some(path), None) => lines.push((rule.to_owned(), path.to_owned())),
                _ => return Err(n + 1),
            }
        }
        Ok(Allowed(lines))
    }

    /// The line that lets `finding` through, if one does.
    fn which(&self, finding: &ljos_audit::Finding) -> Option<usize> {
        self.lets_through(finding.code, finding.place.as_deref(), &finding.message)
    }

    /// The line that lets through a finding of rule `code` at `place`
    /// (`file:///…/File.qml:12:5`) saying `message`, if one does.
    fn lets_through(&self, code: &str, place: Option<&str>, message: &str) -> Option<usize> {
        // The place without its column (`…/File.qml:12`), and without its line.
        let line = place
            .and_then(|p| p.rsplit_once(':'))
            .map_or("", |(rest, _)| rest);
        let file = line.rsplit_once(':').map_or("", |(rest, _)| rest);
        self.0.iter().position(|(rule, path)| {
            let at = format!("/{path}");
            rule == code
                && (line.ends_with(&at)
                    || file.ends_with(&at)
                    // A place the message names: `(file:///…/File.qml:115:5)`.
                    || message.contains(&format!("{at}:")))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::{Allowed, Audit, with_plugin_files, with_user_files};
    use ljos::App;
    use ljos::render::Picture;
    use ljos_runtime::{Fault, JsErrorInfo};

    const LAYOUT: &str = "file:///ci/packages/qml/HalC2/Bricks/DefaultLayout.qml:144:21";

    #[test]
    fn allow_reads_rule_and_path_skipping_comments() {
        let allowed =
            Allowed::parse("# a comment\n\na11y-target-size Bricks/DefaultLayout.qml:144  # why\n")
                .unwrap();
        assert_eq!(
            allowed.0,
            [(
                "a11y-target-size".to_owned(),
                "Bricks/DefaultLayout.qml:144".to_owned()
            )]
        );
        assert_eq!(Allowed::parse("ok a.qml\nlone-rule\n").err(), Some(2));
        assert_eq!(Allowed::parse("rule a.qml extra").err(), Some(1));
    }

    #[test]
    fn allow_with_a_line_lets_through_that_line_only() {
        let allowed = Allowed::parse("a11y-target-size Bricks/DefaultLayout.qml:144").unwrap();
        assert_eq!(
            allowed.lets_through("a11y-target-size", Some(LAYOUT), ""),
            Some(0)
        );
        let other = LAYOUT.replace(":144:", ":14:");
        assert_eq!(
            allowed.lets_through("a11y-target-size", Some(&other), ""),
            None
        );
        assert_eq!(
            allowed.lets_through("layout-occluded", Some(LAYOUT), ""),
            None
        );
    }

    #[test]
    fn allow_without_a_line_takes_the_whole_file_on_a_path_boundary() {
        let allowed = Allowed::parse("a11y-target-size DefaultLayout.qml").unwrap();
        assert_eq!(
            allowed.lets_through("a11y-target-size", Some(LAYOUT), ""),
            Some(0)
        );
        let suffix = Allowed::parse("a11y-target-size Layout.qml").unwrap();
        assert_eq!(
            suffix.lets_through("a11y-target-size", Some(LAYOUT), ""),
            None
        );
        assert_eq!(allowed.lets_through("a11y-target-size", None, ""), None);
    }

    #[test]
    fn allow_matches_the_place_a_message_names() {
        let allowed = Allowed::parse("layout-occluded Bricks/ShellWindow.qml:115").unwrap();
        let by = |line: u32| {
            format!(
                "the button is covered by the item (file:///ci/packages/qml/HalC2/Bricks/ShellWindow.qml:{line}:5)"
            )
        };
        assert_eq!(
            allowed.lets_through("layout-occluded", Some(LAYOUT), &by(115)),
            Some(0)
        );
        assert_eq!(
            allowed.lets_through("layout-occluded", Some(LAYOUT), &by(146)),
            None
        );
    }

    #[test]
    fn a_finding_in_a_layout_of_the_user_names_its_file() {
        let home = tempfile::tempdir().unwrap();
        let glass = home.path().join("glass");
        std::fs::create_dir(&glass).unwrap();
        std::fs::write(glass.join("shell.qml"), "").unwrap();
        let place = with_user_files("file:///shell.qml:423:21", &glass);
        assert_eq!(
            place,
            format!("file://{}/shell.qml:423:21", glass.display())
        );
        let allowed = Allowed::parse("layout-occluded glass/shell.qml:423").unwrap();
        assert_eq!(
            allowed.lets_through("layout-occluded", Some(&place), ""),
            Some(0)
        );
        // A brick of the pack stays as it is, in a message too.
        let brick = "covered by the item (file:///HalC2/Bricks/Sidebar.qml:9:1)";
        assert_eq!(with_user_files(brick, &glass), brick);
    }
    #[test]
    fn a_finding_in_a_plugin_names_the_checkouts_file() {
        let checkout = tempfile::tempdir().unwrap();
        let ui = checkout.path().join("plugins/office/ui");
        std::fs::create_dir_all(&ui).unwrap();
        std::fs::write(ui.join("OfficePage.qml"), "").unwrap();
        let running = "file:///home/cache/mc-plugins/env-audit/office/audit-1f/running/ui";
        let place = with_plugin_files(&format!("{running}/OfficePage.qml:6427:9"), checkout.path());
        assert_eq!(
            place,
            format!("file://{}/OfficePage.qml:6427:9", ui.display())
        );
        let allowed =
            Allowed::parse("a11y-hidden-exposed plugins/office/ui/OfficePage.qml:6427").unwrap();
        assert_eq!(
            allowed.lets_through("a11y-hidden-exposed", Some(&place), ""),
            Some(0)
        );
        // A message's place as well, and a file the checkout lacks as it is.
        let message = format!("covered by the item ({running}/OfficePage.qml:9:1)");
        assert_eq!(
            with_plugin_files(&message, checkout.path()),
            format!(
                "covered by the item (file://{}/OfficePage.qml:9:1)",
                ui.display()
            )
        );
        let other = format!("{running}/Gone.qml:9:1");
        assert_eq!(with_plugin_files(&other, checkout.path()), other);
    }

    /// Whether an audit under `allow` fails a scene that raised `faults`, each
    /// a file and how often it threw.
    fn fails(faults: &[(&str, u32)], allow: &str) -> bool {
        let engine = App::new("test").register(crate::register).build_engine();
        let threw = |file: &str| {
            let error = JsErrorInfo {
                message: "Error: stopped".into(),
                file: Some(format!("file:///ci/{file}").into()),
                line: 132,
                column: 5,
                stack: None,
            };
            engine.report_fault(None, Fault::JsException(error));
        };
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("allow");
        std::fs::write(&file, allow).unwrap();
        let mut audit = Audit::default();
        let mut values = vec![file.display().to_string(), "health-fault".to_owned()];
        for option in ["--rules", "--allow"] {
            let taken = audit.option(option, &mut || Ok(values.pop().unwrap()));
            assert_eq!(taken, Ok(true));
        }
        let (audited, noted) = engine.noting_faults(|| {
            for (file, times) in faults {
                (0..*times).for_each(|_| threw(file));
            }
            let picture = Picture::new(100, 100);
            picture.install(&engine);
            let root = engine.create_by_name("QtQuick", "Item", None).unwrap();
            audit.report(&engine, &picture, root).unwrap()
        });
        audited.judge(&noted)
    }

    #[test]
    fn faults_the_engine_no_longer_keeps_are_allowed_by_their_place() {
        let allow = "health-fault Components/Look.ljos";
        let look = ("Components/Look.ljos", 64);
        assert!(!fails(&[look], allow));
        assert!(fails(&[look], "health-fault Components/Input.ljos"));
        // One from elsewhere, though the engine forgot it.
        assert!(fails(&[("Page.ljos", 1), look], allow));
        let both = format!("{allow}\nhealth-fault Page.ljos");
        assert!(!fails(&[("Page.ljos", 1), look], &both));
    }
}
