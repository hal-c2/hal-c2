//! What the loaded MC (`loaded.rs`) says: a working day's projects, threads,
//! timelines, pull requests and plugin data.
//!
//! The day's times run up to the shell's own clock, so "12m" reads the same
//! on every run and a thread never settles because the run is a year later.

use chrono::{DateTime, TimeDelta, Utc};
use serde_json::json;

use crate::json::Json;
use crate::sidebar_model::format_iso;

pub const MC: &str = "mc-audit";
pub const ENVIRONMENT: &str = "env-audit";
/// A second machine of the cluster, which is down.
pub const AWAY_MC: &str = "mc-away";
pub const AWAY_ENVIRONMENT: &str = "env-away";
pub const PROJECTS: usize = 6;
pub const THREADS: usize = 90;
/// The machine that is down has threads `a0`… of its own.
pub const AWAY_THREADS: usize = 3;
/// Threads every tick moves along.
const MOVED: usize = 6;

/// The threads that stay in one state, for a place to open: `t1` and so on.
/// None is a multiple of 4, which are the code-review plugin's.
pub const AGENTS: usize = 1;
pub const APPROVAL: usize = 2;
pub const FAILED: usize = 3;
pub const CHANGED: usize = 5;
pub const LIMITED: usize = 6;
pub const QUESTION: usize = 7;
pub const BACKGROUND: usize = 9;
pub const MOVING: usize = 10;
const FIXED: [usize; 8] = [
    AGENTS, APPROVAL, FAILED, CHANGED, LIMITED, QUESTION, BACKGROUND, MOVING,
];

/// The time the day is at.
#[derive(Clone, Copy)]
pub struct Day {
    now: DateTime<Utc>,
}

fn project_of(t: usize) -> String {
    format!("p{}", t % PROJECTS)
}

fn repository(p: usize) -> String {
    format!("acme/project-{p}")
}

fn pull_request_url(number: usize) -> String {
    format!(
        "https://github.com/{}/pull/{number}",
        repository(CHANGED % PROJECTS)
    )
}

/// The pull request [`CHANGED`]'s thread has.
const PULL_REQUEST: usize = 412;

fn is_review(t: usize) -> bool {
    t.is_multiple_of(4)
}

impl Day {
    pub fn new(now_ms: i64) -> Day {
        Day {
            now: DateTime::from_timestamp_millis(now_ms).unwrap_or_default(),
        }
    }

    fn ago(&self, seconds: usize) -> String {
        format_iso(&(self.now - TimeDelta::seconds(seconds as i64)))
    }

    fn day(&self, days: i64) -> String {
        (self.now + TimeDelta::days(days))
            .format("%Y-%m-%d")
            .to_string()
    }

    fn ms_ago(&self, seconds: i64) -> i64 {
        (self.now - TimeDelta::seconds(seconds)).timestamp_millis()
    }

    fn project(&self, p: usize) -> Json {
        let repository = repository(p);
        json!({
            "id": format!("p{p}"),
            "title": format!("Project {p}"),
            "workspaceRoot": format!("/work/project-{p}"),
            "repositoryIdentity": {
                "canonicalKey": format!("github.com/{repository}"),
                "displayName": repository,
                "name": format!("project-{p}"),
            },
            "createdAt": self.ago(7200),
            "updatedAt": self.ago(7200),
        })
    }

    /// Thread `t` as it is at `tick`.
    pub fn thread(&self, t: usize, tick: usize) -> Json {
        let running = (t + tick).is_multiple_of(9);
        let run = format!("run-{t}-{}", tick / 4);
        let moved = self.ago((7200 - t).saturating_sub(tick * 7));
        let mut row = json!({
            "id": format!("t{t}"),
            "projectId": project_of(t),
            "title": format!("Thread {t}: {}", ["fix the sidebar", "review the pull request",
                "port the page", "find the leak", "write the tests"][t % 5]),
            "branch": format!("feature/work-{t}"),
            "createdAt": self.ago(7200 - t),
            "updatedAt": moved,
            "latestUserMessageAt": moved,
            "runtimeMode": "full-access",
            "interactionMode": "default",
            "modelSelection": {"instanceId": "codex", "model": "gpt-5.5"},
            "latestRunId": run,
            "status": if running { "running" } else { "completed" },
        });
        if running {
            row["activeRunId"] = json!(run);
        }
        if t.is_multiple_of(15) {
            row["pinnedAt"] = json!(self.ago(7200 - t));
        }
        if is_review(t) {
            row["plugin"] = json!({"id": "code-review", "kind": "review", "listed": true});
        }
        if FIXED.contains(&t) {
            self.fix(t, &mut row);
        }
        row
    }

    /// Puts one of the [`FIXED`] threads in its state, newer than the rest so
    /// the sidebar's first rows show every state a row has.
    fn fix(&self, t: usize, row: &mut Json) {
        let run = format!("run-{t}");
        let started = self.ago(60 * (11 + t));
        let mut set = |fields: Json| {
            if let (Json::Object(row), Json::Object(fields)) = (&mut *row, fields) {
                row.extend(fields);
            }
        };
        set(json!({
            "latestRunId": run,
            "activeRunId": null,
            "status": "completed",
            "updatedAt": self.ago(60 * t),
            "latestUserMessageAt": started,
            "latestRunRequestedAt": started,
            "latestRunStartedAt": started,
        }));
        let finished = json!({"latestRunCompletedAt": self.ago(60 * t)});
        let running = json!({"status": "running", "activeRunId": run});
        match t {
            AGENTS => {
                set(running);
                set(json!({"title": "Split the import into workers"}));
            }
            APPROVAL => {
                set(running);
                set(json!({
                    "title": "Clear the build output",
                    "runtimeMode": "approval-required",
                    "pendingRuntimeRequest": {"kind": "command", "requestId": "request-2"},
                }));
            }
            QUESTION => {
                set(running);
                set(json!({
                    "title": "Pick a database for the cache",
                    "pendingRuntimeRequest": {"kind": "user_input", "requestId": "request-7"},
                }));
            }
            FAILED => {
                set(finished);
                set(json!({
                    "title": "Upgrade the toolchain",
                    "status": "failed",
                    "lastErrorClass": "provider_error",
                }));
            }
            LIMITED => {
                set(finished);
                set(json!({
                    "title": "Translate the settings page",
                    "status": "failed",
                    "lastErrorClass": "usage_limit",
                }));
            }
            CHANGED => {
                set(finished);
                set(json!({
                    "title": "Keep the sidebar's place when a thread moves",
                    "lastVisitedAt": self.ago(60 * 30),
                    "pullRequests": [self.linked_pull_request()],
                }));
            }
            BACKGROUND => {
                set(finished);
                set(json!({
                    "title": "Watch the nightly build",
                    "pendingBackgroundTasks": [{"id": "watch-1", "title": "Nightly build"}],
                }));
            }
            _ => {
                set(finished);
                set(json!({
                    "title": "Finish the docs on the laptop",
                    "moving": {"environmentId": AWAY_ENVIRONMENT, "label": "Laptop"},
                }));
            }
        }
    }

    fn linked_pull_request(&self) -> Json {
        json!({
            "host": "github.com",
            "repository": repository(CHANGED % PROJECTS),
            "number": PULL_REQUEST,
            "url": pull_request_url(PULL_REQUEST),
            "source": "manual",
            "snapshot": {
                "title": "Keep the sidebar's place when a thread moves",
                "state": "open",
                "isDraft": false,
                "checksState": "failing",
                "reviewDecision": "changes-requested",
                "mergeability": "conflicting",
                "additions": 128,
                "deletions": 17,
                "headBranch": "feature/work-5",
                "baseBranch": "main",
            },
        })
    }

    /// Everything the sidebar is told first: this machine's rows, then those
    /// of the machine that is down.
    pub fn shell(&self, tick: usize) -> Json {
        let capabilities = json!({
            "threadSettlement": true,
            "threadSnooze": true,
            "threadVisitedTracking": true,
            "threadPinning": true,
            "threadPinReorder": true,
            "threadActiveReorder": true,
            "threadTitleRegeneration": true,
            "threadAutoSettleOptOut": true,
            "pullRequests": true,
            "threadPullRequests": true,
            "threadPullRequestLinking": true,
        });
        let mut rows: Vec<Json> = (0..PROJECTS)
            .map(|p| json!([MC, format!("p{p}"), "project", self.project(p)]))
            .collect();
        rows.extend(
            (0..THREADS).map(|t| json!([MC, format!("t{t}"), "thread", self.thread(t, tick)])),
        );
        rows.push(json!([AWAY_MC, "p0", "project", self.project(0)]));
        rows.extend((0..AWAY_THREADS).map(|t| {
            let mut row = self.thread(t * 4 + 3, 0);
            row["id"] = json!(format!("a{t}"));
            row["projectId"] = json!("p0");
            row["title"] = json!(format!("Left on the laptop {t}"));
            row["status"] = json!("completed");
            row["updatedAt"] = json!(self.ago(60 * (t + 1)));
            row["latestUserMessageAt"] = row["updatedAt"].clone();
            json!([AWAY_MC, format!("a{t}"), "thread", row])
        }));
        json!({
            "t": "shell",
            "mcs": [
                {"mc": MC, "online": true, "epoch": "e1", "rev": tick + 1,
                 "environment": {"environmentId": ENVIRONMENT, "label": "Workstation",
                                 "capabilities": capabilities}},
                {"mc": AWAY_MC, "online": false, "trying": false, "epoch": "e1", "rev": 1,
                 "environment": {"environmentId": AWAY_ENVIRONMENT, "label": "Laptop",
                                 "capabilities": capabilities}},
            ],
            "rows": rows,
        })
    }

    /// What a computer nobody has used yet says instead of [`Day::shell`]: it
    /// is up, alone, and has no project, which is when the wizard shows.
    pub fn new_shell(&self) -> Json {
        let mut shell = self.shell(0);
        shell["rows"] = json!([]);
        if let Some(mcs) = shell["mcs"].as_array_mut() {
            mcs.truncate(1);
        }
        shell
    }

    /// The tick's news: a few threads moved along, never a [`FIXED`] one.
    pub fn moved(&self, tick: usize) -> Json {
        let rows: Vec<Json> = (0..MOVED)
            .map(|i| (tick * MOVED + i * 13) % THREADS)
            .filter(|t| !FIXED.contains(t))
            .map(|t| json!([format!("t{t}"), "thread", self.thread(t, tick)]))
            .collect();
        json!({"t": "shell.rows", "mc": MC, "epoch": "e1", "rev": tick + 1, "rows": rows})
    }

    /// The providers, whose models the composer offers.
    pub fn config(&self) -> Json {
        let effort = json!({
            "id": "reasoningEffort", "label": "Effort", "type": "select",
            "options": [{"id": "low", "label": "Low"},
                        {"id": "medium", "label": "Medium", "isDefault": true},
                        {"id": "high", "label": "High"}],
            "currentValue": "medium",
        });
        let provider = |id: &str, name: &str, models: &[(&str, &str)]| {
            let models: Vec<Json> = models
                .iter()
                .map(|(slug, name)| {
                    json!({"slug": slug, "name": name,
                           "capabilities": {"optionDescriptors": [effort]}})
                })
                .collect();
            json!({"instanceId": id, "driver": id, "displayName": name, "enabled": true,
                   "installed": true, "status": "ready", "models": models})
        };
        json!({
            "t": "config",
            "mc": MC,
            "config": {
                "providers": [
                    provider("codex", "Codex",
                             &[("gpt-5.5", "GPT-5.5"), ("gpt-5.5-mini", "GPT-5.5 Mini")]),
                    provider("claudeAgent", "Claude",
                             &[("claude-opus", "Claude Opus"), ("claude-sonnet", "Claude Sonnet")]),
                ],
                "settings": {},
            },
        })
    }

    /// [`Day::config`] of a computer nobody has used yet: Codex is signed in
    /// and Claude is not.
    pub fn new_config(&self) -> Json {
        let mut config = self.config();
        config["config"]["providers"][0]["auth"] =
            json!({"status": "authenticated", "label": "ChatGPT Plus"});
        config["config"]["providers"][1]["auth"] = json!({"status": "unauthenticated"});
        config
    }

    /// What the wizard finds to import: a repository, two clones of another,
    /// and a folder that is not one.
    fn sessions(&self) -> Json {
        let candidate = |path: &str, git: Json, threads: usize, days: usize, sources: Json| {
            json!({"path": format!("/home/ada/{path}"), "title": path, "git": git,
                   "threadCount": threads, "lastActiveAt": self.ago(days * 86_400),
                   "sources": sources})
        };
        let git = |repository: &str| json!({"remoteKey": format!("github.com/{repository}"), "repository": repository});
        json!({"truncated": false, "candidates": [
            candidate("api", git("acme/api"), 14, 1, json!(["codex", "claudeAgent"])),
            candidate("web", git("acme/web"), 9, 3, json!(["claudeAgent"])),
            candidate("web-next", git("acme/web"), 1, 60, json!(["codex"])),
            candidate("notes", Json::Null, 2, 12, json!(["codex"])),
        ]})
    }

    /// The stream of the thread `id`: a snapshot, then `live`, which is what
    /// ends a timeline's "Loading…". The news doesn't touch it. Nothing for
    /// a thread there isn't.
    pub fn timeline(&self, id: &str) -> Vec<Json> {
        let Some(t) = id.strip_prefix('t').and_then(|t| t.parse::<usize>().ok()) else {
            return Vec::new();
        };
        if t >= THREADS {
            return Vec::new();
        }
        let mut turns = Turns::new(self, t);
        turns.finished(
            "What is left to do on this branch?",
            "The tests pass. What is left is the review.",
        );
        match t {
            AGENTS => turns.with_agents(),
            APPROVAL => turns.waiting_for_approval(),
            QUESTION => turns.with_a_question(),
            FAILED => turns.failed(
                "provider_error",
                "The provider stopped: the database is locked.",
            ),
            LIMITED => turns.failed("usage_limit", "You have reached your usage limit."),
            CHANGED => turns.with_changes(),
            _ => {}
        }
        vec![
            json!({"t": "snapshot", "part": 0, "rows": turns.rows, "done": true,
                   "offset": 1, "handle": "audit", "floor": null}),
            json!({"t": "live", "offset": 1, "handle": "audit"}),
        ]
    }

    /// What plugin `id` publishes on `topic`, the fields its page reads.
    /// None for a topic no page here has data on: the page then shows what it
    /// shows while it waits.
    pub fn topic(&self, id: &str, topic: &str, tick: usize) -> Option<Json> {
        Some(match (id, topic) {
            ("code-review", "threads") => review_threads(tick),
            ("cliproxyapi", topic) => return self.proxy(topic),
            ("code-review", "reviews") => self.reviews(),
            ("issue-tracker", "tracker") => self.tracker(),
            ("maintenance", "maintenance") => self.maintenance(),
            ("memory", "memory") => self.memory(),
            ("office", "office") => self.office(),
            ("planner", "plan") => self.plan(),
            ("planner", "runs") => json!({"runs": [self.plan_run()]}),
            ("planner" | "maintenance", "threads") => json!({}),
            _ => return None,
        })
    }

    fn reviews(&self) -> Json {
        let statuses = [
            "running",
            "queued",
            "waiting",
            "failed",
            "kept",
            "ready",
            "published",
        ];
        let reviews: Vec<Json> = statuses
            .iter()
            .enumerate()
            .map(|(i, status)| {
                let number = 1000 + i * 4;
                let mut review = json!({
                    "key": format!("acme/project-0#{number}"),
                    "repository": "acme/project-0",
                    "number": number,
                    "title": format!("Pull request {number}"),
                    "author": "octocat",
                    "url": format!("https://github.com/acme/project-0/pull/{number}"),
                    "headBranch": format!("feature/work-{}", i * 4),
                    "baseBranch": "main",
                    "headSha": format!("abc{number}"),
                    "status": status,
                    "threadId": format!("t{}", i * 4),
                    "version": format!("audit-{i}"),
                });
                match *status {
                    "failed" => review["error"] = json!("The agent gave no findings."),
                    "waiting" => review["verdict"] = json!("request-changes"),
                    "kept" => review["verdict"] = json!("comment"),
                    "published" => {
                        review["verdict"] = json!("approve");
                        review["publishedAt"] = json!(self.ago(1800));
                    }
                    "ready" => {
                        review["untrusted"] = json!("octocat is not a collaborator.");
                    }
                    _ => {}
                }
                review
            })
            .collect();
        json!({"reviews": reviews, "problem": null, "pausedUntil": null, "unwatched": [],
               "watching": ["acme/project-0"], "activation": "automatic",
               "checkedAt": self.ago(60)})
    }

    fn tracker(&self) -> Json {
        let issues: Vec<Json> = (0..8)
            .map(|i| {
                let repository = repository(i % 2);
                json!({
                    "key": format!("{repository}#{}", 200 + i),
                    "repository": repository,
                    "number": 200 + i,
                    "title": format!("Issue {}: the sidebar forgets where it was", 200 + i),
                    "author": "octocat",
                    "labels": if i.is_multiple_of(3) { vec!["bug", "priority:P1"] } else { vec!["bug"] },
                    "milestone": if i.is_multiple_of(4) { json!("1.0") } else { Json::Null },
                    "assignees": ["sam"],
                    "createdAt": self.ago(7200),
                    "updatedAt": self.ago(600 * i),
                    "url": format!("https://github.com/{repository}/issues/{}", 200 + i),
                    "blockedBy": [],
                    "pullRequests": [],
                    "subIssues": {"total": 3, "completed": i % 3},
                })
            })
            .collect();
        let repositories = [
            json!({"repository": repository(0)}),
            json!({"repository": repository(1)}),
        ];
        let run = json!({
            "id": "run-1", "action": "prioritise", "repository": repository(0),
            "status": "proposed", "threadId": "t4",
            "summary": "Two issues are worth doing first.",
            "report": {"items": [
                {"repository": repository(0), "number": 200, "priority": "P1",
                 "labels": ["bug"], "reason": "It loses the user's place."},
                {"repository": repository(0), "number": 202, "priority": "P2",
                 "labels": [], "duplicates": [204], "reason": "Rare."},
            ]},
        });
        json!({"repositories": repositories, "issues": issues, "runs": [run], "threads": {},
               "checkedAt": self.ms_ago(60), "looking": false, "problem": null})
    }

    fn maintenance(&self) -> Json {
        let run = |id: &str, status: &str, fields: Json| {
            let mut run = json!({
                "id": id, "repository": repository(0), "trigger": "scheduled", "mode": "fix",
                "categories": ["deps", "docs-drift"], "date": self.day(0),
                "threadId": "t4", "status": status, "branch": "maintenance/today",
                "base": "main", "createdAt": self.ms_ago(900), "report": null, "prUrl": null,
                "error": null, "publishError": null,
            });
            if let (Json::Object(run), Json::Object(fields)) = (&mut run, fields) {
                run.extend(fields);
            }
            run
        };
        let report = json!({
            "summary": "Bumped lodash; react 19 needs a person.",
            "categories": [
                {"category": "deps",
                 "applied": [{"title": "chore(deps): bump lodash"}],
                 "deferred": [{"item": "react 18 › 19", "reason": "major bump",
                               "command": "npm install react@19"}]},
                {"category": "docs-drift"},
            ],
        });
        json!({
            "repositories": [
                {"repository": repository(0), "project": "Project 0",
                 "nextRunAt": self.ms_ago(-86_400), "lastRunAt": self.ms_ago(900)},
                {"repository": repository(1), "project": null, "nextRunAt": null,
                 "lastRunAt": null},
            ],
            "runs": [
                run("running", "running", json!({})),
                run("waiting", "waiting", json!({"report": report})),
                run("failed", "failed", json!({"error": "The agent gave no report."})),
            ],
            "schedule": "weekly",
            "publishing": "draft",
        })
    }

    fn memory(&self) -> Json {
        json!({
            "revision": 3,
            "scopes": [
                {"key": "user", "title": "You", "kind": "user", "entities": 1,
                 "observations": 2, "relations": 0},
                {"key": "git:github.com/acme/project-0", "title": "acme/project-0",
                 "kind": "repository", "entities": 2, "observations": 2, "relations": 1},
            ],
            "pending": [{
                "id": "p1", "scope": "git:github.com/acme/project-0", "title": "acme/project-0",
                "op": "create",
                "input": {"entities": [{"name": "auth-service", "type": "service",
                                        "observations": ["Tokens last a day"]}]},
                "by": {"threadId": "t1", "threadTitle": "Split the import into workers",
                       "provider": "codex", "model": "gpt-5.5", "tier": "untrusted-external"},
                "reason": "the conversation called WebFetch",
                "at": self.ago(600),
            }],
            "held": null,
            "unsaved": null,
        })
    }

    /// The office plugin's people: a thread in each state, and a worker.
    fn office(&self) -> Json {
        let people: Vec<Json> = [
            (AGENTS, "working", json!("typing"), Json::Null),
            (
                BACKGROUND,
                "working",
                json!("reading"),
                json!(format!("t{AGENTS}")),
            ),
            (APPROVAL, "asking", Json::Null, Json::Null),
            (FAILED, "failed", Json::Null, Json::Null),
            (CHANGED, "idle", Json::Null, Json::Null),
        ]
        .into_iter()
        .map(|(t, state, activity, parent)| {
            let question =
                (state == "asking").then(|| json!({"kind": "approval", "since": self.ago(120)}));
            json!({"id": format!("t{t}"), "title": format!("Work on part {t}"),
                   "projectId": project_of(t), "project": format!("Project {}", t % PROJECTS),
                   "parentId": parent, "provider": "claudeAgent", "model": "claude-opus",
                   "state": state, "activity": activity, "question": question,
                   "since": self.ago(120)})
        })
        .collect();
        json!({"people": people, "talks": []})
    }

    /// The CLIProxyAPI plugin's topics: a proxy that runs, with an account
    /// that works and one to sign in again.
    fn proxy(&self, topic: &str) -> Option<Json> {
        let account = |provider: &str, email: &str, status: &str, message: &str| {
            json!({"id": format!("{provider}.json"), "name": format!("{provider}.json"),
                   "provider": provider, "email": email, "status": status, "message": message,
                   "disabled": false, "unavailable": status != "active"})
        };
        Some(match topic {
            "status" => json!({
                "mode": "run", "state": "running", "message": "", "pid": 4242, "restarts": 0,
                "output": [], "version": "8.1.35", "pinned": "8.1.35", "latest": null,
                "binary": "/data/cliproxyapi/bin/cli-proxy-api", "source": "download",
                "address": "http://127.0.0.1:8317", "error": null,
                "instances": [
                    {"name": "claude", "instanceId": "plugin_cliproxyapi_claude",
                     "label": "Claude via CLIProxyAPI", "state": "added"},
                    {"name": "codex", "instanceId": "plugin_cliproxyapi_codex",
                     "label": "Codex via CLIProxyAPI", "state": "dismissed"},
                ],
            }),
            "accounts" => json!({"signIn": null, "accounts": [
                account("claude", "ada@example.com", "active", ""),
                account("codex", "ada@example.com", "error", "Sign in again"),
            ]}),
            "usage" => json!({"rows": [
                {"day": self.day(0), "account": "ada@example.com", "model": "claude-opus",
                 "requests": 31, "failed": 1, "inputTokens": 91_000, "outputTokens": 12_500,
                 "cachedTokens": 0, "reasoningTokens": 0, "totalTokens": 103_500},
            ]}),
            "keys" => json!({"keys": [
                {"provider": "claude", "id": "k1", "name": "", "baseUrl": "",
                 "keys": ["sk-a…mnop"]},
            ]}),
            "logs" => json!({"lines": ["POST /v1/messages 200", "POST /v1/messages 429"]}),
            _ => return None,
        })
    }

    fn plan(&self) -> Json {
        let view = |id: &str, name: &str, layout: &str, group: &str| {
            json!({"id": id, "name": name, "layout": layout,
                   "filter": {"text": "", "statuses": [], "labels": [], "projects": [],
                              "owners": [], "hideDone": false},
                   "groupBy": group, "sortBy": "manual", "zoom": "week",
                   "fields": ["status", "owner", "start", "due", "progress"],
                   "showDependencies": true, "showBaseline": false})
        };
        let item = |i: i64, title: &str, status: &str, owner: &str, start: i64, due: i64| {
            json!({"id": format!("i{i}"), "title": title, "notes": "", "kind": "task",
                   "status": status, "start": self.day(start), "due": self.day(due),
                   "progress": null, "parent": null,
                   "after": if i > 1 { vec![format!("i{}", i - 1)] } else { vec![] },
                   "labels": ["backend"], "owner": owner, "projectId": "p0", "order": i,
                   "issue": null, "pullRequests": [], "threads": [], "feedback": [],
                   "baseline": null, "syncError": null})
        };
        json!({
            "items": [
                item(1, "Rate limits", "doing", "sam", -3, 4),
                item(2, "Audit log", "todo", "dana", 5, 9),
                item(3, "Docs", "todo", "dana", 10, 14),
            ],
            "views": [view("timeline", "Timeline", "gantt", "none"),
                      view("board", "Board", "board", "status"),
                      view("list", "All tasks", "list", "none")],
            "updates": [], "today": self.day(0), "actions": [],
            "projects": [{"id": "p0", "title": "Project 0", "repository": repository(0)}],
            "sync": {"repositories": [repository(0)], "board": "", "mode": "off",
                     "problem": null, "unwatched": [], "checkedAt": null,
                     "slack": {"channel": null, "problem": null}},
            "planFeedback": [],
        })
    }

    fn plan_run(&self) -> Json {
        json!({"id": "r1", "action": "replan", "label": "Replan", "kind": "action",
               "status": "proposed", "itemIds": ["i2"], "projectId": "p0", "threadId": null,
               "startedAt": self.ago(600), "summary": "The audit log slips a week.",
               "feedback": [],
               "changes": [{"id": "c1", "op": "update", "itemId": "i2",
                            "fields": {"due": self.day(16)}, "reason": "The schema slipped",
                            "dismissed": false}]})
    }

    /// What the MC answers `method` with; none for a method it doesn't serve.
    pub fn answer(&self, method: &str) -> Option<Json> {
        Some(match method {
            "orchestration.getTurnDiff" | "orchestration.getFullThreadDiff" => {
                json!({"diff": DIFF})
            }
            "review.getDiffPreview" => json!({"sources": [
                {"kind": "working-tree", "diff": DIFF, "truncated": false},
                {"kind": "branch-range", "diff": DIFF, "baseRef": "main",
                 "headRef": "feature/work-5", "truncated": false},
            ]}),
            "agentSessions.scan" => self.sessions(),
            "vcs.listRefs" => json!({"refs": []}),
            "pullRequests.list" => self.pull_requests(),
            "pullRequests.invalidate" => json!({}),
            "pullRequests.linkedThreads" => json!({"threads": []}),
            "pullRequests.detail" => self.pull_request(),
            "pullRequests.activity" => json!({
                "comments": [{"id": "c1", "kind": "comment", "author": {"login": "sam"},
                              "body": "Does this keep the place on a **pinned** thread too?",
                              "createdAt": self.ago(1200)}],
                "commentCount": 1, "commentsTruncated": false, "reviewThreads": [],
                "commits": [],
            }),
            "pullRequests.filesViewed" => json!({"files": [], "truncated": false}),
            "pullRequests.stack" => Json::Null,
            "POST /api/pull-requests/diff" => json!({"patch": DIFF, "nextCursor": null}),
            _ => return None,
        })
    }

    fn pull_requests(&self) -> Json {
        let entries: Vec<Json> = (0..6)
            .map(|i| {
                let p = if i == 0 {
                    CHANGED % PROJECTS
                } else {
                    i % PROJECTS
                };
                let number = PULL_REQUEST + i;
                json!({
                    "provider": "github", "host": "github.com", "projectId": format!("p{p}"),
                    "projectTitle": format!("Project {p}"), "repository": repository(p),
                    "number": number,
                    "title": if i == 0 {
                        "Keep the sidebar's place when a thread moves".to_owned()
                    } else {
                        format!("Pull request {number}")
                    },
                    "url": format!("https://github.com/{}/pull/{number}", repository(p)),
                    "author": {"login": if i.is_multiple_of(2) { "octocat" } else { "sam" }},
                    "headBranch": format!("feature/work-{}", CHANGED + i), "baseBranch": "main",
                    "state": "open", "isDraft": i == 3,
                    "mergeability": if i == 0 { "conflicting" } else { "mergeable" },
                    "additions": 128 * (i + 1), "deletions": 17 * i,
                    "createdAt": self.ago(7200), "updatedAt": self.ago(600 * (i + 1)),
                    "viewerReviewRequested": i == 1, "labels": [],
                })
            })
            .collect();
        json!({"viewers": {"github.com": "octocat"}, "providers": [], "entries": entries,
               "errors": [], "truncated": false, "nextCursors": {}})
    }

    fn pull_request(&self) -> Json {
        json!({
            "repository": repository(CHANGED % PROJECTS), "number": PULL_REQUEST,
            "title": "Keep the sidebar's place when a thread moves",
            "body": "The list jumped when a thread moved to the top.\n\nIt now keeps its place.",
            "url": pull_request_url(PULL_REQUEST), "author": {"login": "octocat"},
            "state": "open", "isDraft": false,
            "capabilities": {"actions": ["merge", "close"],
                             "mergeMethods": ["merge", "squash", "rebase"]},
            "mergeCapabilities": {"merge": true, "squash": true, "rebase": true},
            "viewerPermissions": {"actions": ["merge", "close"], "stackRebase": false},
            "mergeability": "conflicting", "headBranch": "feature/work-5", "baseBranch": "main",
            "behindBy": 2, "additions": 128, "deletions": 17,
            "reviewers": [{"login": "sam"}], "labels": [{"name": "bug"}],
            "checks": [
                {"name": "Unit tests", "status": "failure", "description": "2 failed",
                 "url": "https://example.invalid/checks/1"},
                {"name": "Lint", "status": "success", "description": "",
                 "url": "https://example.invalid/checks/2"},
            ],
            "createdAt": self.ago(7200), "updatedAt": self.ago(600),
        })
    }
}

/// The code-review plugin's `threads` topic at `tick`: a review a review
/// thread, as the plugin's MC part publishes it (`threads/1` takes
/// `@thread_fields` and adds `version`): flat `number` and `url`, which
/// `ReviewHeader.qml` reads as `review.number` and `review.url`, and no
/// findings (those are on the `reviews` topic).
pub fn review_threads(tick: usize) -> Json {
    let mut out = serde_json::Map::new();
    for t in (0..THREADS).filter(|t| is_review(*t)) {
        let status = ["queued", "running", "waiting", "published"][(t + tick) % 4];
        let number = 1000 + t;
        out.insert(
            format!("t{t}"),
            json!({
                "key": format!("audit-org/audit-repo#{number}"),
                "repository": "audit-org/audit-repo",
                "number": number,
                "title": format!("Pull request {number}"),
                "url": format!("https://example.invalid/pr/{number}"),
                "headBranch": format!("feature/work-{t}"),
                "baseBranch": "main",
                "status": status,
                "verdict": if (t + tick).is_multiple_of(3) { "approve" } else { "comment" },
                "version": format!("audit-{t}-{tick}"),
                "sandboxed": false,
            }),
        );
    }
    Json::Object(out)
}

/// A thread's turns, as the rows of its stream.
struct Turns<'a> {
    day: &'a Day,
    t: usize,
    run: String,
    ordinal: usize,
    rows: Vec<Json>,
}

impl<'a> Turns<'a> {
    fn new(day: &'a Day, t: usize) -> Turns<'a> {
        Turns {
            day,
            t,
            run: String::new(),
            ordinal: 0,
            rows: Vec::new(),
        }
    }

    fn started(&self) -> String {
        self.day.ago(60 * (11 + self.t))
    }

    /// A row of the stream: an entity of `kind`.
    fn entity(&mut self, kind: &str, id: &str, mut fields: Json) {
        fields["id"] = json!(id);
        self.rows.push(json!([kind, id, fields]));
    }

    /// The next item of the turn.
    fn item(&mut self, kind: &str, status: &str, fields: Json) {
        self.ordinal += 1;
        let id = format!("item-{}", self.ordinal);
        let mut item = json!({
            "type": kind, "runId": self.run, "ordinal": self.ordinal, "status": status,
            "startedAt": self.started(), "updatedAt": self.started(),
        });
        if let (Json::Object(item), Json::Object(fields)) = (&mut item, fields) {
            item.extend(fields);
        }
        self.entity("turn-item", &id, item);
    }

    fn finished(&mut self, question: &str, answer: &str) {
        let (asked, answered) = (self.day.ago(7200 - self.t), self.day.ago(7199 - self.t));
        self.run = format!("run-{}-history", self.t);
        let run = self.run.clone();
        self.entity(
            "run",
            &run,
            json!({"ordinal": 1, "status": "completed", "startedAt": asked,
                   "completedAt": answered}),
        );
        let times = json!({"startedAt": asked, "updatedAt": answered});
        for (kind, text) in [("user_message", question), ("assistant_message", answer)] {
            let mut fields = times.clone();
            fields["text"] = json!(text);
            self.item(kind, "completed", fields);
        }
    }

    /// Starts the thread's latest turn, which asks `question`.
    fn turn(&mut self, status: &str, question: &str) {
        self.run = format!("run-{}", self.t);
        let run = self.run.clone();
        let completed = if status == "running" {
            Json::Null
        } else {
            json!(self.day.ago(60 * self.t))
        };
        let started = self.started();
        self.entity(
            "run",
            &run,
            json!({"ordinal": 2, "status": status, "requestedAt": started,
                   "startedAt": started, "completedAt": completed}),
        );
        self.item("user_message", "completed", json!({"text": question}));
    }

    fn with_agents(&mut self) {
        self.turn(
            "running",
            "Split the import into workers and run them together.",
        );
        self.item(
            "assistant_message",
            "completed",
            json!({"text": "Three workers have a slice each:\n\n- the **parser**\n- the store\n- the tests\n\nI'll merge them when all three are green."}),
        );
        self.item(
            "command_execution",
            "completed",
            json!({"input": "git switch -c feature/import-workers", "exitCode": 0}),
        );
        for (slug, title, status) in [
            ("parser", "Port the parser", "running"),
            ("store", "Move the store", "running"),
            ("tests", "Write the import tests", "running"),
            ("survey", "List what imports the old module", "completed"),
        ] {
            let id = format!("task-{slug}");
            let child = format!("thread-{slug}");
            let started = self.day.ago(400);
            let completed = if status == "running" {
                Json::Null
            } else {
                json!(self.day.ago(300))
            };
            let run = self.run.clone();
            self.entity(
                "subagent",
                &id,
                json!({"threadId": format!("t{}", self.t), "runId": run, "childThreadId": child,
                       "prompt": title, "title": title, "model": "gpt-5.5", "status": status,
                       "startedAt": started, "completedAt": completed, "updatedAt": started}),
            );
            self.item(
                "subagent",
                status,
                json!({"subagentId": id, "childThreadId": child, "startedAt": started,
                       "completedAt": completed}),
            );
        }
        self.item(
            "command_execution",
            "running",
            json!({"input": "cargo test -p import", "startedAt": self.day.ago(120)}),
        );
    }

    fn waiting_for_approval(&mut self) {
        self.turn("running", "Clear the build output and build again.");
        self.entity(
            "runtime-request",
            "request-2",
            json!({"status": "pending", "responseCapability": {"type": "live"}}),
        );
        self.item(
            "approval_request",
            "waiting",
            json!({"requestId": "request-2", "requestKind": "command",
                   "prompt": "rm -rf dist"}),
        );
    }

    fn with_a_question(&mut self) {
        self.turn("running", "Add a cache for the search results.");
        self.entity(
            "runtime-request",
            "request-7",
            json!({"status": "pending", "responseCapability": {"type": "live"}}),
        );
        self.item(
            "user_input_request",
            "waiting",
            json!({"requestId": "request-7", "questions": [{
                "id": "database", "header": "Database", "question": "Which database?",
                "options": [
                    {"label": "SQLite", "description": "One file, nothing to run."},
                    {"label": "Postgres", "description": "Shared by every machine."},
                ],
                "multiSelect": false, "allowCustomAnswer": true,
            }]}),
        );
    }

    fn failed(&mut self, class: &str, message: &str) {
        self.turn("failed", "Carry on with the next file.");
        self.item(
            "error",
            "failed",
            json!({"title": "The turn failed", "failure": {
                "class": class, "code": "turn_failed", "message": message, "retryable": true}}),
        );
    }

    fn with_changes(&mut self) {
        self.turn("completed", "Keep the sidebar's place when a thread moves.");
        let files = [("src/sidebar.rs", 3, 1), ("src/list.rs", 2, 0)];
        for (path, additions, deletions) in files {
            self.item(
                "file_change",
                "completed",
                json!({"fileName": path, "additions": additions, "deletions": deletions}),
            );
        }
        self.item(
            "assistant_message",
            "completed",
            json!({"text": "The list keeps its place now. `anchor` holds the first row in view:\n\n```rust\nlet anchor = list.first_visible();\n```"}),
        );
        let run = self.run.clone();
        self.entity(
            "checkpoint",
            "cp-1",
            json!({"scopeId": "scope-1", "runId": run, "appRunOrdinal": 1, "status": "ready"}),
        );
        let files: Vec<Json> = files
            .iter()
            .map(|(path, additions, deletions)| {
                json!({"path": path, "kind": "modified", "additions": additions,
                       "deletions": deletions})
            })
            .collect();
        self.item(
            "checkpoint",
            "completed",
            json!({"checkpointId": "cp-1", "scopeId": "scope-1", "files": files}),
        );
    }
}

/// The change [`CHANGED`]'s turn made.
const DIFF: &str = "\
diff --git a/src/list.rs b/src/list.rs
index 1111111..2222222 100644
--- a/src/list.rs
+++ b/src/list.rs
@@ -1,3 +1,5 @@
 pub struct List {
     rows: Vec<Row>,
+    /// The first row in view, kept in place.
+    anchor: Option<RowId>,
 }
diff --git a/src/sidebar.rs b/src/sidebar.rs
index 3333333..4444444 100644
--- a/src/sidebar.rs
+++ b/src/sidebar.rs
@@ -10,5 +10,7 @@ impl Sidebar {
     fn moved(&mut self, thread: &Thread) {
-        self.list.reset();
+        let anchor = self.list.first_visible();
+        self.list.place(thread);
+        self.list.keep(anchor);
         self.changed();
     }
 }
";
