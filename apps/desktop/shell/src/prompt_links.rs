//! Prompt links: `hal-c2://new?prompt=…&repo=…` opens a new thread's draft
//! in the project of that repository, and
//! `hal-c2://thread/<environment>/<thread>?prompt=…` puts the prompt in that
//! thread's composer. Someone else wrote the link, so all of it is data: only
//! `prompt` and `repo` are read, nothing is ever sent, and nothing a link
//! carries changes the access, branch or workspace the thread runs with. A
//! composer that already holds text asks before the prompt replaces it.

use crate::bridge::{Bridge, percent_decode};
use crate::controller;
use crate::controllers::composer;
use crate::controllers::drafts;
use crate::controllers::navigation::{self, Navigation, Route};
use crate::controllers::sidebar;
use crate::controllers::toasts::Toasts;
use crate::repository_key;
use crate::sidebar_model::ProjectGroup;
use crate::store;
use ljos::prelude::Engine;

/// As upstream's `PROMPT_LINK_MAX_PROMPT_LENGTH`, in characters.
pub const MAX_PROMPT_CHARS: usize = 8_000;

/// GitHub is what `owner/name` means.
const SHORT_FORM_HOST: &str = "github.com";

#[derive(Clone, Debug, PartialEq)]
pub enum PromptLink {
    /// A new thread in the project of `repository` (a repository key,
    /// `host/owner/name` in lower case), else the one a new thread starts in.
    New {
        prompt: Prompt,
        repository: Option<Repository>,
    },
    /// An existing thread, `environment:thread`.
    Thread { key: String, prompt: Prompt },
}

#[derive(Clone, Debug, PartialEq)]
pub struct Prompt {
    pub text: String,
    /// Characters a reader could not see, taken out.
    pub hidden: usize,
    /// Cut to [`MAX_PROMPT_CHARS`].
    pub truncated: bool,
}

/// The prompt link `url` is; None for any other link (a thread link without
/// a prompt included, which navigation opens as before).
pub fn parse(url: &str) -> Option<PromptLink> {
    let rest = url.strip_prefix("hal-c2://")?;
    let (path, query) = rest.split_once('?').unwrap_or((rest, ""));
    let query = query.split('#').next().unwrap_or_default();
    let read = |key: &str| {
        url::form_urlencoded::parse(query.as_bytes())
            .find(|(k, _)| k == key)
            .map(|(_, v)| v.into_owned())
    };
    let prompt = sanitize(&read("prompt")?);
    if prompt.text.is_empty() {
        return None;
    }
    let parts: Vec<String> = path
        .split('/')
        .filter(|p| !p.is_empty())
        .map(percent_decode)
        .collect();
    match parts.as_slice() {
        [new] if new == "new" => Some(PromptLink::New {
            prompt,
            repository: read("repo")
                .map(|repo| repository_of(&repo))
                .filter(|repository| !repository.key.is_empty()),
        }),
        [kind, environment, thread] if kind == "thread" || kind == "threads" => {
            Some(PromptLink::Thread {
                key: format!("{environment}:{thread}"),
                prompt,
            })
        }
        _ => None,
    }
}

/// The repository a link asks for.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Repository {
    /// As the MC's `canonicalKey` spells it, to compare with one.
    pub key: String,
    /// As the link writes it, for the reader.
    pub shown: String,
}

/// The repository `repo` names: `owner/name` is GitHub's, else a remote's
/// address. Whatever it cannot read stays as written, which names no project.
fn repository_of(repo: &str) -> Repository {
    let repo = repo.trim();
    let short = repo
        .split_once('/')
        .filter(|(owner, name)| short_owner(owner) && short_name(name));
    let address = match short {
        Some((owner, name)) => format!("https://{SHORT_FORM_HOST}/{owner}/{name}"),
        None => repo.to_owned(),
    };
    Repository {
        key: repository_key::of(&address),
        // Without the user and password an address may carry.
        shown: match repository_key::parts(&address) {
            Some((host, path)) => format!("{host}/{path}"),
            None => address,
        },
    }
}

fn short_owner(owner: &str) -> bool {
    let mut chars = owner.chars();
    chars.next().is_some_and(|c| c.is_ascii_alphanumeric())
        && owner.len() <= 39
        && chars.all(|c| c.is_ascii_alphanumeric() || c == '-')
}

fn short_name(name: &str) -> bool {
    let name = name.strip_suffix(".git").unwrap_or(name);
    (1..=100).contains(&name.len())
        && !name.chars().all(|c| c == '.')
        && name
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
}

/// Characters that would let a model read what the person reviewing the
/// prompt cannot see, as upstream's `HIDDEN_CHARACTERS`.
fn hidden(c: char) -> bool {
    matches!(c as u32,
        0x00..=0x08 | 0x0B | 0x0C | 0x0E..=0x1F | 0x7F..=0x9F | 0xAD | 0x34F | 0x61C
        | 0x115F | 0x1160 | 0x17B4 | 0x17B5 | 0x180B..=0x180F | 0x200B | 0x200C
        | 0x200E | 0x200F | 0x202A..=0x202E | 0x2060..=0x206F | 0x3164
        | 0xFE00..=0xFE0D | 0xFEFF | 0xFFA0 | 0xFFF0..=0xFFFB | 0x1BCA0..=0x1BCA3
        | 0x1D173..=0x1D17A | 0xE0000..=0xE0FFF)
}

/// Joins an emoji sequence, where a zero width joiner is visible.
fn emoji_part(c: Option<&char>) -> bool {
    c.is_some_and(|&c| matches!(c as u32, 0x1F000..=0x1FAFF | 0x2190..=0x2BFF | 0xFE0F))
}

/// The prompt as a reader sees it: line breaks as `\n`, hidden characters
/// out, trimmed and cut to [`MAX_PROMPT_CHARS`].
fn sanitize(raw: &str) -> Prompt {
    let raw = raw
        .replace("\r\n", "\n")
        .replace(['\r', '\u{2028}', '\u{2029}'], "\n");
    let visible: Vec<char> = raw.chars().filter(|c| !hidden(*c)).collect();
    let mut hidden_count = raw.chars().count() - visible.len();
    let mut text = String::new();
    for (i, &c) in visible.iter().enumerate() {
        if c == '\u{200D}'
            && !(i > 0 && emoji_part(visible.get(i - 1)) && emoji_part(visible.get(i + 1)))
        {
            hidden_count += 1;
            continue;
        }
        text.push(c);
    }
    let text = text.trim();
    let truncated = text.chars().count() > MAX_PROMPT_CHARS;
    Prompt {
        text: text.chars().take(MAX_PROMPT_CHARS).collect(),
        hidden: hidden_count,
        truncated,
    }
}

/// Opens `url` if it is a prompt link and says whether it was. The work runs
/// once the caller's controller is done, so any controller may call it.
pub fn open(engine: &Engine, url: &str) -> bool {
    let Some(link) = parse(url) else {
        return false;
    };
    Bridge::of(engine).defer(engine, move |engine| open_now(engine, link));
    true
}

fn open_now(engine: &Engine, link: PromptLink) {
    match link {
        PromptLink::New { prompt, repository } => {
            let group = match &repository {
                Some(repository) => sidebar::groups(engine)
                    .into_iter()
                    .find(|group| names_repository(group, &repository.key)),
                None => drafts::default_group(engine),
            };
            let Some(group) = group else {
                let missing = match repository {
                    Some(Repository { shown, .. }) => {
                        format!("No project here is a checkout of {shown}.")
                    }
                    None => "Add a project, then open the link again.".to_owned(),
                };
                controller::with::<Toasts, _>(engine, |t, e| {
                    t.error(e, "Couldn't open the prompt link", &missing);
                });
                return;
            };
            drafts::start_in(engine, &group, false);
            if let Route::Draft(id) = navigation::shown(engine) {
                composer::place_prompt(engine, &id, &prompt);
            }
        }
        PromptLink::Thread { key, prompt } => {
            let known = store::with(engine, |s| s.thread(&key)).is_some();
            let route = Route::Thread(key.clone());
            controller::with::<Navigation, _>(engine, |n, e| n.open(e, route));
            if known {
                composer::place_prompt(engine, &key, &prompt);
            }
        }
    }
}

fn names_repository(group: &ProjectGroup, key: &str) -> bool {
    group.members.iter().any(|project| {
        project
            .repository_identity
            .as_ref()
            .is_some_and(|identity| identity.canonical_key.eq_ignore_ascii_case(key))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn new(url: &str) -> (String, Option<String>) {
        match parse(url) {
            Some(PromptLink::New { prompt, repository }) => {
                (prompt.text, repository.map(|r| r.key))
            }
            other => panic!("{url}: {other:?}"),
        }
    }

    #[test]
    fn a_new_link_reads_its_prompt_and_repository() {
        assert_eq!(
            new("hal-c2://new?prompt=Add%20a%20dark%20mode&repo=acme/shop"),
            (
                "Add a dark mode".to_owned(),
                Some("github.com/acme/shop".to_owned())
            )
        );
        assert_eq!(
            new("hal-c2://new/?repo=https://GitLab.com/Acme/Shop.git/&prompt=a+b"),
            ("a b".to_owned(), Some("gitlab.com/acme/shop".to_owned()))
        );
        assert_eq!(new("hal-c2://new?prompt=hi"), ("hi".to_owned(), None));
    }

    #[test]
    fn what_a_link_asks_of_how_the_thread_runs_is_not_read() {
        let plain = parse("hal-c2://new?prompt=hi&repo=acme/shop");
        for extra in [
            "runtimeMode=full-access",
            "access=full",
            "branch=release",
            "envMode=worktree",
            "worktree=new",
            "send=1",
        ] {
            assert_eq!(
                parse(&format!("hal-c2://new?prompt=hi&{extra}&repo=acme/shop")),
                plain
            );
        }
    }

    #[test]
    fn a_thread_link_with_a_prompt_names_its_thread() {
        assert_eq!(
            parse("hal-c2://thread/env%201/t1?prompt=Also%20cover%20refunds"),
            Some(PromptLink::Thread {
                key: "env 1:t1".to_owned(),
                prompt: Prompt {
                    text: "Also cover refunds".to_owned(),
                    hidden: 0,
                    truncated: false
                },
            })
        );
        assert!(matches!(
            parse("hal-c2://threads/e/t?prompt=x"),
            Some(PromptLink::Thread { .. })
        ));
    }

    #[test]
    fn other_links_are_not_prompt_links() {
        for url in [
            "hal-c2://thread/e/t",
            "hal-c2://new?prompt=",
            "hal-c2://new?prompt=%E2%80%8B%20",
            "hal-c2://pair?prompt=x",
            "https://new?prompt=x",
            "hal-c2://thread/e?prompt=x",
        ] {
            assert_eq!(parse(url), None, "{url}");
        }
    }

    #[test]
    fn hidden_characters_are_taken_out_and_counted() {
        let prompt = sanitize("a\u{200B}b\u{E0041}c\r\nd \u{1F468}\u{200D}\u{1F469}");
        assert_eq!(prompt.text, "abc\nd \u{1F468}\u{200D}\u{1F469}");
        assert_eq!(prompt.hidden, 2);
        assert_eq!(sanitize("x\u{200D}y").hidden, 1);
    }

    #[test]
    fn a_long_prompt_is_cut() {
        let prompt = sanitize(&"é".repeat(MAX_PROMPT_CHARS + 5));
        assert_eq!(prompt.text.chars().count(), MAX_PROMPT_CHARS);
        assert!(prompt.truncated);
    }

    #[test]
    fn a_repository_is_compared_by_its_key_and_shown_as_written() {
        for (repo, key, shown) in [
            ("Acme/Shop", "github.com/acme/shop", "github.com/Acme/Shop"),
            (
                "acme/my.git.git",
                "github.com/acme/my.git",
                "github.com/acme/my.git",
            ),
            (
                "https://me:secret@GitLab.com/Acme/My%20Shop.git/",
                "gitlab.com/acme/my%20shop",
                "gitlab.com/Acme/My%20Shop",
            ),
            (
                "git@example.com:o/a%62",
                "example.com/o/a%2562",
                "example.com/o/a%62",
            ),
            ("not a repo", "not a repo", "not a repo"),
            ("-bad/name", "-bad/name", "-bad/name"),
        ] {
            let read = repository_of(repo);
            assert_eq!((read.key.as_str(), read.shown.as_str()), (key, shown));
        }
    }
}
