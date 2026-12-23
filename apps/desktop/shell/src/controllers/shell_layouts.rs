//! `shellLayouts`: which layout the windows have, and trying another. The
//! layouts are the user's own shell file, the built-in one and the ones the
//! app ships (`apps/desktop/examples`); `runtime` shows them.
//!
//! The choice is this device's `shellLayout`, a name and never a file: absent
//! it is the user's own shell, or the built-in one for a user with none.
//! Trying a layout shows it without saving it, so going back, a restart and a
//! layout that does not load all end at the one that was kept. One per
//! process: every window has the same layout.
//!
//! Publishes `shellLayouts`:
//!   {layouts: [{id, title, description, current, kept}],
//!    trying: "" | id,
//!    error: null | {id, title, text}}
//! where `current` is the layout shown now, `kept` the one to go back to, and
//! `error` why the last one asked for is not shown.
//!
//! Actions: `shellLayout.try {id}`, `shellLayout.keep`, `shellLayout.back`.
//! Commands: `shellLayout.select` (a menu) and `shellLayout.back`, which has a
//! shortcut, as a layout need not have a way to settings.
//!
//! The desktop's alone ([`crate::start`]): the phone has one layout.

use ljos::prelude::Engine;
use serde_json::json;

use crate::bridge::Bridge;
use crate::commands::{Choice, Commands};
use crate::controller::{self, Controller, Init, Me, Registration, Scope, Window};
use crate::controllers::keybindings::Keymap;
use crate::controllers::settings::Settings;
use crate::controllers::toasts::{Action, Toasts};
use crate::json::Json;
use crate::runtime::{self, Layout};

const KEY: &str = "shellLayouts";
pub const PREFERENCE: &str = "shellLayout";
pub const SELECT: &str = "shellLayout.select";
pub const BACK: &str = "shellLayout.back";

/// The user's own shell, which the preference names by being absent.
const YOURS: &str = "yours";
const BUILT_IN: &str = "builtin";
const GLASS: &str = "glass";

struct Shipped {
    id: &'static str,
    title: &'static str,
    description: &'static str,
    /// Its shell's address beside Main.ljos.
    source: &'static str,
}

const SHIPPED: [Shipped; 5] = [
    Shipped {
        id: "minimal",
        title: "Minimal",
        description: "One title bar over your threads and the conversation.",
        source: "minimal/shell.qml",
    },
    Shipped {
        id: "terminal",
        title: "Terminal",
        description: "A status line with the folder, the counts and the model.",
        source: "terminal/shell.qml",
    },
    Shipped {
        id: "dashboard",
        title: "Dashboard",
        description: "An icon rail and a drawer of widgets, with a cat at play.",
        source: "dashboard/shell.qml",
    },
    Shipped {
        id: "folders",
        title: "Folders",
        description: "A folder explorer beside your threads.",
        source: "folders/shell.ljos",
    },
    Shipped {
        id: GLASS,
        title: "Glass",
        description: "Floating panes, the shape of a Mac app.",
        source: "glass/shell.qml",
    },
];

/// The shipped layouts offered here: the built-in one is Glass on a Mac.
fn shipped() -> impl Iterator<Item = &'static Shipped> {
    SHIPPED
        .iter()
        .filter(|s| s.id != GLASS || !cfg!(target_os = "macos"))
}

/// The layout a preference names; one this version does not ship is none.
fn read_preference(value: Option<&Json>) -> &'static str {
    match value.and_then(Json::as_str) {
        Some(BUILT_IN) => BUILT_IN,
        Some(GLASS) if cfg!(target_os = "macos") => BUILT_IN,
        Some(id) => shipped().find(|s| s.id == id).map_or(YOURS, |s| s.id),
        None => YOURS,
    }
}

fn layout_of(id: &str) -> Layout {
    match SHIPPED.iter().find(|s| s.id == id) {
        Some(shipped) => Layout::Shipped(shipped.source),
        None if id == BUILT_IN => Layout::BuiltIn,
        None => Layout::Yours,
    }
}

fn title_of(id: &str) -> &'static str {
    match SHIPPED.iter().find(|s| s.id == id) {
        Some(shipped) => shipped.title,
        None if id == BUILT_IN => "Built-in",
        None => "Your layout",
    }
}

/// "the Minimal layout", "your layout".
fn named(id: &str) -> String {
    if id == YOURS {
        "your layout".to_owned()
    } else {
        format!("the {} layout", title_of(id))
    }
}

fn capitalized(text: &str) -> String {
    let mut chars = text.chars();
    chars.next().map_or_else(String::new, |first| {
        first.to_uppercase().chain(chars).collect()
    })
}

#[derive(Clone, PartialEq, Eq)]
struct Failure {
    id: &'static str,
    why: String,
}

pub struct ShellLayouts {
    bridge: Bridge,
    me: Me<ShellLayouts>,
    kept: &'static str,
    trying: Option<&'static str>,
    failure: Option<Failure>,
    /// The notice that a layout is being tried: its window and its id.
    notice: Option<(String, String)>,
}

/// What [`crate::start`] adds for the desktop.
pub fn registration() -> Registration {
    Registration::new::<ShellLayouts>("shellLayouts", &[KEY], Scope::Shared)
}

/// Whether this app has layouts to choose from.
pub fn offered(engine: &Engine) -> bool {
    controller::controller::<ShellLayouts>(engine).is_some()
}

/// Keeps the layout being tried, if one is.
pub fn keep(engine: &Engine) {
    controller::with::<ShellLayouts, _>(engine, |c, engine| c.keep(engine));
}

impl Controller for ShellLayouts {
    fn new(init: Init<'_, Self>) -> Self {
        // The preferences are read before the first window opens, so it opens
        // with the layout they name.
        let me = init.me.clone();
        Settings::of(init.engine).on_device_changed(move |engine| {
            me.run_after(engine, |c, engine| c.read_settings(engine));
        });
        let me = init.me.clone();
        runtime::on_shown(init.engine, move |engine| {
            me.run_after(engine, |c, engine| c.shown_changed(engine));
        });
        let layouts = ShellLayouts {
            bridge: init.bridge,
            me: init.me,
            kept: YOURS,
            trying: None,
            failure: None,
            notice: None,
        };
        layouts.publish(init.engine);
        layouts
    }

    fn attach(&mut self, engine: &Engine, _window: &Window) {
        let commands = Commands::of(engine);
        let me = self.me.clone();
        commands.add_menu(engine, SELECT, "Change layout", move |engine| {
            let mut choices = Vec::new();
            let me = me.clone();
            controller::with::<ShellLayouts, _>(engine, |c, engine| {
                choices = c.choices(engine, &me);
            });
            choices
        });
        commands.set_terms(
            SELECT,
            &["change layout", "layout", "shell", "appearance", "window"],
        );
        let me = self.me.clone();
        commands.add(engine, BACK, "Back to the layout I had", move |engine| {
            me.run(engine, |c, engine| c.back(engine));
        });
        commands.set_terms(BACK, &["undo layout", "layout", "shell"]);
        self.present_back(engine);
    }

    fn handle(&mut self, engine: &Engine, action: &str, payload: &Json) -> bool {
        match action {
            "shellLayout.try" => {
                let id = payload.get("id").and_then(Json::as_str).unwrap_or_default();
                self.try_layout(engine, id);
            }
            "shellLayout.keep" => self.keep(engine),
            "shellLayout.back" => self.back(engine),
            _ => return false,
        }
        true
    }
}

impl ShellLayouts {
    /// The layouts there are to choose from, the user's own first.
    fn ids(engine: &Engine) -> Vec<&'static str> {
        let own = runtime::user_shell_exists(engine).then_some(YOURS);
        own.into_iter()
            .chain([BUILT_IN])
            .chain(shipped().map(|s| s.id))
            .collect()
    }

    /// `id` as the list has it: without a shell of their own, the user's
    /// layout is the built-in one.
    fn listed(engine: &Engine, id: &'static str) -> &'static str {
        if id == YOURS && !runtime::user_shell_exists(engine) {
            BUILT_IN
        } else {
            id
        }
    }

    fn current(&self) -> &'static str {
        self.trying.unwrap_or(self.kept)
    }

    fn try_layout(&mut self, engine: &Engine, id: &str) {
        let Some(id) = Self::ids(engine).into_iter().find(|known| *known == id) else {
            return;
        };
        if id == Self::listed(engine, self.kept) {
            return self.back(engine);
        }
        // For a user with no shell the two are one, and their own is what is
        // kept: a shell they write later is then shown.
        let id = if id == BUILT_IN && !runtime::user_shell_exists(engine) {
            YOURS
        } else {
            id
        };
        if self.trying == Some(id) {
            return;
        }
        // Ljós keeps showing the last version of the user's shell that loads,
        // which is not the file they mean.
        if id == YOURS
            && let Some(why) = runtime::refused_save(engine)
        {
            return self.give_back(engine, id, why);
        }
        self.trying = Some(id);
        self.failure = None;
        self.show(engine);
    }

    /// The layout `id`, asked for, does not load: the one kept is shown.
    fn give_back(&mut self, engine: &Engine, id: &'static str, why: String) {
        self.end_trial(engine);
        let text = format!("You are back at the layout you had. {why}");
        self.tell_failure(engine, Failure { id, why }, &text);
        self.show(engine);
    }

    pub fn keep(&mut self, engine: &Engine) {
        let Some(id) = self.trying else {
            return;
        };
        let value = if id == YOURS { Json::Null } else { json!(id) };
        // Not saved, it is still only tried: the settings say why.
        if !Settings::of(engine).write_device(engine, PREFERENCE, value) {
            return;
        }
        self.kept = id;
        self.end_trial(engine);
        self.publish(engine);
    }

    pub fn back(&mut self, engine: &Engine) {
        self.failure = None;
        self.end_trial(engine);
        self.show(engine);
    }

    fn end_trial(&mut self, engine: &Engine) {
        self.trying = None;
        if let Some((window, id)) = self.notice.take() {
            controller::in_window(engine, &window, || {
                controller::with::<Toasts, _>(engine, |toasts, engine| toasts.dismiss(engine, &id));
            });
        }
    }

    /// The preferences were read, or changed: here, or by another desktop.
    fn read_settings(&mut self, engine: &Engine) {
        let value = Settings::of(engine).device_value(PREFERENCE);
        let kept = read_preference(value.as_ref());
        if kept == self.kept {
            return;
        }
        self.kept = kept;
        // What it says is of the last one asked for.
        self.failure = None;
        if self.trying == Some(kept) {
            self.end_trial(engine);
        }
        self.show(engine);
    }

    /// Gives the windows the layout they should have, once no controller
    /// runs: a shell asks for things as it is made. [`Self::shown_changed`]
    /// follows, at once when they have it already.
    fn show(&mut self, engine: &Engine) {
        let layout = layout_of(self.current());
        if runtime::layout(engine) == layout {
            return self.shown_changed(engine);
        }
        self.publish(engine);
        self.bridge
            .defer(engine, move |engine| runtime::set_layout(engine, layout));
    }

    /// The windows show something else, or say why they do not.
    fn shown_changed(&mut self, engine: &Engine) {
        let current = self.current();
        if runtime::layout(engine) != layout_of(current) {
            // Another was asked for meanwhile, and is on its way.
            return;
        }
        match runtime::layout_failure(engine) {
            None => {
                if self.failure.as_ref().is_some_and(|f| f.id == current) {
                    self.failure = None;
                }
                if self.trying.is_some() {
                    self.tell_trial(engine);
                }
            }
            Some(why) if self.trying.is_some() => {
                return self.give_back(engine, current, why);
            }
            // The user's own is the error overlay's to tell of.
            Some(why) if current != YOURS => {
                let failure = Failure { id: current, why };
                if self.failure.as_ref() != Some(&failure) {
                    let text = format!("The built-in layout is shown instead. {}", failure.why);
                    self.tell_failure(engine, failure, &text);
                }
            }
            Some(_) => {}
        }
        self.publish(engine);
    }

    fn tell_failure(&mut self, engine: &Engine, failure: Failure, text: &str) {
        let title = format!("{} did not load", capitalized(&named(failure.id)));
        self.failure = Some(failure);
        controller::with::<Toasts, _>(engine, |toasts, engine| toasts.error(engine, &title, text));
    }

    /// Says a layout is being tried, with the ways out of it, in the window
    /// it was asked for in. A layout tried after another takes its notice.
    fn tell_trial(&mut self, engine: &Engine) {
        let title = format!("Trying {}", named(self.current()));
        let shortcut = Keymap::of(engine).shortcut_label(engine, BACK);
        let text = if shortcut.is_empty() {
            String::new()
        } else {
            format!("{shortcut} goes back to the one you had.")
        };
        if let Some((window, id)) = &self.notice {
            // One the user closed stays closed for as long as they try.
            controller::in_window(engine, window, || {
                controller::with::<Toasts, _>(engine, |toasts, engine| {
                    toasts.update(engine, id, &title, &text)
                });
            });
            return;
        }
        let (keep, back) = (self.me.clone(), self.me.clone());
        let id = controller::with::<Toasts, _>(engine, |toasts, engine| {
            toasts.show_actions(
                engine,
                "info",
                &title,
                &text,
                vec![
                    Action::new("Keep", move |engine| {
                        keep.run(engine, |c, engine| c.keep(engine))
                    }),
                    Action::new("Back to what I had", move |engine| {
                        back.run(engine, |c, engine| c.back(engine))
                    }),
                ],
                0,
            )
        });
        self.notice = id.map(|id| (controller::window_id(engine), id));
    }

    fn choices(&self, engine: &Engine, me: &Me<ShellLayouts>) -> Vec<Choice> {
        let mut choices = Vec::new();
        if let Some(trying) = self.trying {
            let run = me.clone();
            choices.push(Choice::new(
                "layout:keep",
                &format!("Keep {}", named(Self::listed(engine, trying))),
                move |engine| run.run(engine, |c, engine| c.keep(engine)),
            ));
            let run = me.clone();
            choices.push(Choice::new(
                "layout:back",
                &format!("Back to {}", named(Self::listed(engine, self.kept))),
                move |engine| run.run(engine, |c, engine| c.back(engine)),
            ));
        }
        let current = Self::listed(engine, self.current());
        choices.extend(Self::ids(engine).into_iter().map(|id| {
            let run = me.clone();
            let mut choice = Choice::new(&format!("layout:{id}"), title_of(id), move |engine| {
                run.run(engine, |c, engine| c.try_layout(engine, id))
            });
            choice.description = description_of(id).to_owned();
            choice.current = id == current;
            choice.terms = vec!["layout".to_owned(), "shell".to_owned()];
            choice
        }));
        choices
    }

    /// The way back is offered while there is one.
    fn present_back(&self, engine: &Engine) {
        let commands = Commands::of(engine);
        commands.set_enabled(engine, BACK, self.trying.is_some());
        commands.set_listed(engine, BACK, self.trying.is_some());
    }

    fn publish(&self, engine: &Engine) {
        controller::each_window(engine, |engine| self.present_back(engine));
        let (current, kept) = (
            Self::listed(engine, self.current()),
            Self::listed(engine, self.kept),
        );
        let layouts: Vec<Json> = Self::ids(engine)
            .into_iter()
            .map(|id| {
                json!({
                    "id": id,
                    "title": title_of(id),
                    "description": description_of(id),
                    "current": id == current,
                    "kept": id == kept,
                })
            })
            .collect();
        let error = self.failure.as_ref().map(|failure| {
            json!({
                "id": failure.id,
                "title": format!("{} did not load", capitalized(&named(failure.id))),
                "text": failure.why,
            })
        });
        self.bridge.publish(
            engine,
            KEY,
            json!({
                "layouts": layouts,
                "trying": self.trying.map_or("", |id| Self::listed(engine, id)),
                "error": error,
            }),
        );
    }
}

fn description_of(id: &str) -> &'static str {
    match SHIPPED.iter().find(|s| s.id == id) {
        Some(shipped) => shipped.description,
        None if id == BUILT_IN => "Threads, the conversation and its tools, side by side.",
        None => "The shell file you wrote, as it is.",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_preference_names_a_shipped_layout_or_none() {
        for shipped in shipped() {
            assert_eq!(read_preference(Some(&json!(shipped.id))), shipped.id);
        }
        assert_eq!(read_preference(Some(&json!(BUILT_IN))), BUILT_IN);
        for other in [json!("cockpit"), json!("../../x"), json!(3), json!(null)] {
            assert_eq!(read_preference(Some(&other)), YOURS, "{other}");
        }
        assert_eq!(read_preference(None), YOURS);
    }

    #[test]
    fn every_shipped_layout_is_in_the_checkout() {
        let examples = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../examples");
        for shipped in &SHIPPED {
            assert!(
                examples.join(shipped.source).is_file(),
                "{}",
                shipped.source
            );
        }
    }
}
