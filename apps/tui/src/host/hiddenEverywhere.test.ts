// Nothing the host publishes names a hidden thread. Each state below puts words found nowhere else
// (titles, questions, what a subagent was asked and said) where the user can read them; hiding is
// switched on, and then every key the host publishes, and the screen, is searched for them. The
// terminal's notifications are the `notifications` key, its alerts being in-app only, and it sets no
// window title: `page` and `status` are all there is of one.
//
// Where the MC puts a thread's words (the contracts' fields, and the texts apps/server-ex builds
// from a title). A new one goes on this list, and its words in the fixtures.
//
// Covered by a state here:
//   thread rows: title, sideChats, pending requests         list, notices, menus, `withWhatIsAsked`
//   a request: prompt, question, secret's reason            on screen, and under a shown parent
//   subagents: title, prompt, progress, result, checkout    agents panel, `withoutHidden`
//   a workflow's agents: label                              agents panel, `withoutHidden`
//   turn items of a subagent, news of delegated tasks       timeline, `withoutHidden`
//   background work: description, command                   timeline, `withoutHidden`
//   a move: message, notes, refusals (thread_move.ex)       status line, `sayable`; its pickers
//   other refusals that start with a title (orchestration,  status line, pinned error, status
//     side_chat, rollback, thread_archive)                    history, `sayable`
//   linked threads of a pull request: title                 picker
//   storage cleanup: threadTitle; page history: threadTitle their pages
// Open, each a state of `LEAKS` below:
//   flow runs: the trigger's summary, a node's preview and error        no thread's id with them
//   scheduled task runs: error                                          no thread's id with it
//   issue tracker runs: title, summary, error, report                   `threadId`, not read here
//   an agent's error on a Space page (`errorText`), no state yet         `threadId`, not read here
// Excepted: a message already sent, the agent's own calls and their results (thread_read and
//   thread_wait name threads), a handoff's or a merge's summary and the MC's notices in a
//   conversation that is shown. What the user named themselves: a scheduled task, a page, a flow,
//   a git branch or a folder, though it may be called as a thread is.
// Not drawn by the terminal client: push activities, the shell contract's threadTitle (desktop),
//   a plugin's own pages (memory, web-push), a `turn.finished` for extensions, the CLI's output.
import { afterEach, beforeEach, describe, expect, it } from "bun:test";
import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";

import {
  addProject,
  addThread,
  change,
  env,
  type EnvThread,
  flush,
  threadNamed,
  ui,
} from "../../features/support/environment.ts";
import { thread } from "../../features/support/fakeClient.ts";
import { fakeFlows } from "../../features/support/fakeFlows.ts";
import { fakeSpaceMc } from "../../features/support/fakeSpaceMc.ts";
import { vcsStatus } from "../../features/support/gitWorld.ts";
import { chooseRow } from "../../features/support/settingsWorld.ts";
import { openPullRequest } from "../../features/support/steps/pull-request-actions.steps.ts";
import { secretCard } from "../../features/support/steps/secret-card.steps.ts";
import { chooseCommand, openMenu, selectThread } from "../../features/support/threadUi.ts";
import {
  activity,
  approvalRequest,
  deferred,
  message,
  questionRequest,
} from "../../features/support/threadWorld.ts";
import { pressKey, settle, snapshot, typeText, type World } from "../../features/support/world.ts";
import type { TuiSelectState } from "./composerState.ts";

const OPEN = "Notes";
/** A subagent of the open thread that is shown. */
const CLERK = "Clerk";
// A hidden thread with its subagent and side chat, those of a shown thread, and one elsewhere.
const PLAN = "Quokka ledger";
const PLAN_AGENT = "Zebrafish chores";
const PLAN_CHAT = "Wombat aside";
const AGENT = "Ibexes report";
const CHAT = "Narwhal chat";
const AWAY = "Pangolin trip";
const OLD = "Echidna archive";
const QUESTION = "Capybara or not?";
const PROMPT = "Count the mandrills";
const RESULT = "Okapis were counted";
const MEMBER = "Wallaby step";
const WORDS = [
  PLAN,
  PLAN_AGENT,
  PLAN_CHAT,
  AGENT,
  CHAT,
  AWAY,
  OLD,
  QUESTION,
  PROMPT,
  RESULT,
  MEMBER,
].map((text) => /[a-z]{6,}/i.exec(text.replace("Count the ", ""))![0].toLowerCase());

/** A question's note, as `source_notes/4` of thread_move.ex writes it. */
const LEFT = `The terminal default of ${PLAN} is running on here; it will be closed. Its scrollback goes with ${PLAN}.`;
const TASK = {
  id: "task-1",
  title: "Nightly triage",
  prompt: "Triage the new issues",
  projectId: "p1",
  enabled: true,
  modelSelection: { instanceId: "codex", model: "gpt-5" },
  schedule: { type: "interval", everyMs: 3_600_000 },
  workspaceStrategy: { type: "root" },
  threadId: null,
  runCount: 1,
  lastRunStatus: "failed",
  lastRunError: null,
  nextRunAt: null,
};

let ctx: World;
const ids: Record<string, string> = {};
const state = (key: string) => ctx.host!.state.get(key) as any;
const select = () => state("select") as TuiSelectState;

/** All text in `value`, that of a line drawn in pieces as one. */
function textIn(value: unknown, seen = new Set<object>()): string {
  if (typeof value === "string") return `${value}\n`;
  if (typeof value !== "object" || value === null || seen.has(value)) return "";
  if (ArrayBuffer.isView(value)) return "";
  seen.add(value);
  const { chunks } = value as { chunks?: ReadonlyArray<{ text: string }> };
  const drawn = Array.isArray(chunks) ? `${chunks.map(({ text }) => text).join("")}\n` : "";
  return (
    drawn +
    Object.entries(value)
      .map(([key, part]) => `${key}\n${textIn(part, seen)}`)
      .join("")
  );
}
/** Each key that says one of the words, and which: `["select: quokka"]`. */
const published = () =>
  ctx.host!.state.keys().flatMap((key) => {
    const text = textIn(ctx.host!.state.get(key)).toLowerCase();
    return WORDS.filter((word) => text.includes(word)).map((word) => `${key}: ${word}`);
  });
async function expectNone() {
  await settle(ctx);
  expect(published()).toEqual([]);
  const screen = (await snapshot(ctx)).toLowerCase();
  expect(WORDS.filter((word) => screen.includes(word))).toEqual([]);
}
async function hide(on: boolean) {
  ctx.fake!.settings.emitServerSettings({
    ...DEFAULT_SERVER_SETTINGS,
    hiddenThreadTags: ["demo"],
    hideTaggedThreads: on,
  });
  await flush(ctx);
  await settle(ctx);
}
const under = (parentThreadId: string, sideChat = false) => ({
  rootThreadId: parentThreadId,
  parentThreadId,
  relationshipToParent: sideChat ? ("fork" as const) : ("subagent" as const),
  ...(sideChat ? { sideChat } : {}),
});
const turn = (stateOf: string) =>
  ({
    turnId: "turn-1",
    state: stateOf,
    requestedAt: "2026-07-15T11:00:00.000Z",
    startedAt: "2026-07-15T11:00:00.000Z",
    completedAt: stateOf === "running" ? null : "2026-07-15T11:05:00.000Z",
    assistantMessageId: null,
  }) as unknown as EnvThread["latestTurn"];
const patch = async (title: string, fields: object) => {
  change(ctx, () => Object.assign(threadNamed(ctx, title), fields));
  await flush(ctx);
};
const detail = async (title: string, fields: object = {}) => {
  const { id, projectId } = threadNamed(ctx, title);
  ctx.fake!.emitThread({ ...thread(), id, projectId, title, ...fields } as never);
  await settle(ctx);
};
/** `title` asks the user something, and its own thread holds what. */
const asks = async (title: string, kind: "approval" | "input" | "secret") => {
  const request = {
    approval: approvalRequest("r1", QUESTION, 1),
    input: questionRequest("r1", [{ id: "q", question: QUESTION, options: ["Yes"] }], 1),
    secret: secretCard("r1", { reason: QUESTION }),
  }[kind];
  await detail(title, { activities: [request] });
  await patch(title, {
    session: { status: "running" },
    latestTurn: turn("running"),
    hasPendingApprovals: kind === "approval",
    hasPendingUserInput: kind !== "approval",
    hasPendingSecret: kind === "secret",
    openRequests: [{ id: "r1", kind }],
  });
  await settle(ctx);
};
const dispatch = async (action: string, title: string, more: object = {}) => {
  ctx.host!.dispatch(action, { key: `local:${ids[title]}`, ...more });
  await settle(ctx);
};
const mention = async (title: string) => {
  await typeText(ctx, "@");
  await settle(ctx);
  await typeText(ctx, title.split(" ")[0]!);
  await settle(ctx);
};
const command = async (name: string) => {
  await chooseCommand(ctx, name);
  await settle(ctx);
};
const choose = async (label: string) => {
  const index = select().options.findIndex((option) => option.label.includes(label));
  expect(index, `no "${label}" in ${JSON.stringify(select().options)}`).toBeGreaterThanOrEqual(0);
  while (select().index < index) await pressKey(ctx, "Down");
  while (select().index > index) await pressKey(ctx, "Up");
  await pressKey(ctx, "Enter");
  await settle(ctx);
};
/** Move the plan to the laptop; the MC answers `answer`, or holds on to it. */
const move = async (answer: () => Promise<unknown>) => {
  ctx.fake!.override("moveThread", answer as never);
  await dispatch("thread.move", PLAN);
  await choose("laptop");
};

beforeEach(async () => {
  ctx = { tags: [], cleanups: [] } as unknown as World;
  env(ctx).machines = ["here", "laptop"].map((label) => ({
    id: `env-${label}`,
    label,
    online: true,
  }));
  const here = { projectId: addProject(ctx, "shop", "here").id, machine: "here" };
  const there = { projectId: addProject(ctx, "shop", "laptop").id, machine: "laptop" };
  const tags = ["demo"];
  const add = (title: string, fields: object = {}) => {
    // The fake's own ids are made of the title.
    const id = `t${env(ctx).created}`;
    ids[title] = addThread(ctx, title, { id, ...here, ...fields }).id;
  };
  add(PLAN, { tags });
  add(PLAN_AGENT, { lineage: under(ids[PLAN]!) });
  add(PLAN_CHAT, { lineage: under(ids[PLAN]!, true) });
  add(AWAY, { ...there, tags });
  add(OLD, { tags, archivedAt: "2026-07-01T00:00:00.000Z" });
  add(OPEN);
  add(AGENT, { tags, lineage: under(ids[OPEN]!) });
  add(CHAT, { tags, lineage: under(ids[OPEN]!, true) });
  add(MEMBER, { tags, lineage: under(ids[OPEN]!) });
  add(CLERK, { lineage: under(ids[OPEN]!) });
  ctx.hostOptions = { environmentId: () => "env-here", ...ctx.hostOptions } as never;
  await ui(ctx);
  await hide(false);
  await selectThread(ctx, OPEN);
  await detail(OPEN);
});
afterEach(async () => {
  for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

/** The open thread after a hidden subagent, and one that is shown, worked for it. */
const worked = (status = "completed") => {
  const task = {
    childThreadId: ids[AGENT],
    title: AGENT,
    prompt: PROMPT,
    progress: RESULT,
    result: RESULT,
    checkout: { worktreePath: "/trees/ibexes-report", branch: "hal-c2/ibexes-report" },
  };
  const agent = {
    driver: "codex",
    model: null,
    status,
    stop: null,
    startedAt: null,
    completedAt: null,
    updatedAt: "2026-07-15T11:00:00.000Z",
  };
  const workflow = {
    name: "Chores",
    phases: [],
    agents: [{ index: 0, label: MEMBER, childThreadId: ids[MEMBER], state: "running" }],
  };
  const clerk = { childThreadId: ids[CLERK], title: CLERK, prompt: "File it", progress: null };
  const news = (id: string, seconds: number, childThreadId: string, turnItem: object) =>
    activity(id, seconds, {
      summary: `${AGENT} finished`,
      payload: {
        title: `${AGENT} finished`,
        detail: RESULT,
        icon: "subagent",
        status: "completed",
        childThreadId,
        turnItem,
      },
    } as never);
  return {
    subagents: [
      // At its follow-up, a task of its own in the same thread; the news is of the one before.
      { id: "task-3", otherTaskIds: ["task-1"], ...agent, ...task },
      { id: "task-2", ...agent, ...clerk, result: null, workflow },
    ],
    messages: [message("m1", "user", "go", 0)],
    activities: [
      news("a1", 1, ids[AGENT]!, { type: "subagent", ...task }),
      // Of two tasks at once: it goes by the first one's thread, and has both answers.
      news("a2", 2, ids[CLERK]!, {
        type: "notification",
        source: { kind: "delegated_task", taskIds: ["task-2", "task-1"] },
        detail: RESULT,
      }),
    ],
  };
};

interface State {
  readonly name: string;
  /** Puts it there. Every word in `says` is then published somewhere beside the thread list. */
  readonly set: () => Promise<unknown>;
  readonly says: ReadonlyArray<string>;
  /** What is shown for it without a word of it, and has to go too. */
  readonly shows?: () => unknown;
  /** What still happens once it is hidden. */
  readonly later?: () => Promise<unknown>;
}
let held: ReturnType<typeof deferred<unknown>>;
const moved = () => ({
  status: "moved",
  threadId: ids[PLAN],
  machine: "laptop",
  environmentId: "env-laptop",
  projectId: threadNamed(ctx, PLAN).projectId,
  message: `${PLAN} moved to laptop.`,
  notes: [],
});
const STATES: ReadonlyArray<State> = [
  {
    name: "an alert of a turn that ended, and one that asks",
    set: async () => {
      await patch(PLAN, { session: { status: "running" }, latestTurn: turn("running") });
      await patch(PLAN, { session: { status: "idle" }, latestTurn: turn("completed") });
    },
    says: ["notifications: quokka"],
    later: () => asks(PLAN, "approval"),
  },
  {
    name: "a draft that mentions it",
    set: async () => {
      await mention(PLAN);
      await pressKey(ctx, "Enter");
    },
    says: ["composer: quokka"],
  },
  {
    name: "a draft that mentions one on another machine",
    set: async () => {
      await mention(AWAY);
      await pressKey(ctx, "Enter");
    },
    says: ["composer: pangolin"],
  },
  { name: "the menu of mentions", set: () => mention(PLAN), says: ["select: quokka"] },
  ...(["approval", "input", "secret"] as const).map((kind): State => ({
    name: `what a hidden subagent of the open thread asks (${kind})`,
    set: () => asks(AGENT, kind),
    says: { approval: [], input: ["composer: capybara"], secret: ["composer: ibexes"] }[kind],
    shows: () => state("composer").childRequest,
    later: () => asks(AGENT, kind),
  })),
  ...(["approval", "input", "secret"] as const).map((kind): State => ({
    name: `what the hidden thread on screen asks (${kind})`,
    set: async () => {
      await selectThread(ctx, PLAN);
      await asks(PLAN, kind);
    },
    says: ["page: quokka", kind === "approval" ? "approvals: capybara" : "userInput: capybara"],
    later: () => asks(PLAN, kind),
  })),
  {
    name: "a hidden side chat beside the open thread",
    set: async () => {
      await dispatch("thread.open", CHAT);
      await dispatch("thread.open", OPEN);
      await asks(CHAT, "input");
    },
    says: ["sideChat: narwhal"],
    shows: () => state("composer").childRequest,
  },
  {
    name: "what a hidden subagent was asked and said, in the panel and the conversation",
    set: async () => {
      await detail(OPEN, worked());
      ctx.host!.dispatch("rightPanel.open", { id: "agents" });
    },
    says: ["agents: ibexes", "agents: okapis", "agents: wallaby", "timeline: okapis"],
    later: () => detail(OPEN, worked()),
  },
  {
    name: "the work of a hidden subagent that is waited on",
    set: () => {
      const awaited = { taskType: "subagent", awaited: true };
      return detail(OPEN, {
        ...worked("running"),
        pendingBackgroundTasks: [
          { taskId: "task-1", subagentId: "task-1", description: AGENT, ...awaited },
          {
            taskId: "b2",
            taskType: "command_execution",
            description: PROMPT,
            command: PROMPT,
            startedBy: "task-1",
          },
        ],
      });
    },
    says: ["timeline: ibexes", "timeline: mandrills"],
  },
  {
    name: "where it can move to",
    set: () => dispatch("thread.move", PLAN),
    says: ["select: quokka"],
  },
  {
    name: "the question whether to stop it first",
    set: async () => {
      await patch(PLAN, { session: { status: "running" } });
      await dispatch("thread.move", PLAN);
      await choose("laptop");
    },
    says: ["select: quokka"],
  },
  {
    name: "a move that ended",
    set: () => move(async () => moved()),
    says: ["status: quokka"],
    // The list comes again, and puts back what the status line said last.
    later: () => patch(OPEN, { updatedAt: "2026-07-15T11:59:00.000Z" }),
  },
  ...(
    [
      ["ends", () => held.resolve(moved())],
      ["is refused", () => held.reject(new Error(`${PLAN} is running. Stop it first.`))],
      [
        "asks",
        () =>
          held.resolve({
            status: "confirm",
            message: `${PLAN} leaves files behind.`,
            notes: [LEFT],
          }),
      ],
      [
        "asks for a project",
        () =>
          held.resolve({
            status: "choose_project",
            message: `Where does ${PLAN} go?`,
            projects: [{ id: "x", title: "site", workspaceRoot: "/site" }],
          }),
      ],
    ] as const
  ).map(([how, end]): State => ({
    name: `a move under way, which ${how}`,
    set: () => {
      held = deferred<unknown>();
      ctx.held = 1;
      return move(() => held.promise);
    },
    says: ["status: quokka"],
    later: async () => {
      end();
      await settle(ctx);
    },
  })),
  {
    name: "an error that stays on the status line, and the history it is in",
    set: async () => {
      ctx.fake!.override("archiveThread", () => Promise.reject(new Error(`${PLAN} is busy.`)));
      await dispatch("thread.archive", PLAN);
    },
    says: ["statusError: quokka", "statusRow: quokka"],
    later: () => command("Show status history"),
  },
  {
    name: "what is refused only after it was hidden",
    set: async () => {
      held = deferred<unknown>();
      ctx.held = 1;
      ctx.fake!.override("archiveThread", () => held.promise as never);
      await dispatch("thread.archive", PLAN);
    },
    says: [],
    later: async () => {
      ctx.held = 0;
      held.reject(new Error(`${PLAN} is busy.`));
      await settle(ctx);
    },
  },
  {
    name: "the words of a link to it",
    set: () =>
      detail(OPEN, {
        messages: [
          message("m1", "assistant", `See [this](hal-c2://thread/env-here/${ids[PLAN]}).`, 0),
        ],
      }),
    says: ["timeline: quokka"],
  },
  {
    name: "whose message it was",
    set: () =>
      detail(OPEN, {
        messages: [
          {
            ...message("m1", "user", "12 tests added", 0),
            createdBy: "agent",
            senderThreadId: ids[PLAN],
          },
        ],
      }),
    says: ["timeline: quokka"],
  },
  {
    name: "what the open thread is a fork of, and the question whether to merge it back",
    set: async () => {
      const fork = { ...under(ids[PLAN]!), relationshipToParent: "fork" as const };
      await patch(OPEN, { lineage: fork, latestTurn: turn("completed") });
      await detail(OPEN, { messages: [message("m1", "user", "go", 0)] });
      expect(published()).toContain("timeline: quokka");
      await command("Merge back into its source…");
    },
    says: ["select: quokka"],
  },
  {
    name: "the closed side chats of the open thread",
    set: async () => {
      addThread(ctx, "Another", {
        projectId: threadNamed(ctx, OPEN).projectId,
        machine: "here",
        lineage: under(ids[OPEN]!, true),
      });
      await patch(OPEN, {});
      await command("Reopen a side chat…");
    },
    says: ["select: narwhal"],
  },
  { name: "its menu", set: () => openMenu(ctx, PLAN), says: [] },
  { name: "its new name", set: () => dispatch("thread.rename", PLAN), says: ["overlay: quokka"] },
  { name: "its deletion", set: () => dispatch("thread.delete", PLAN), says: ["overlay: quokka"] },
  {
    name: "the archive",
    set: () => command("Open archived threads"),
    says: ["select: echidna"],
  },
  {
    name: "the threads linked to the open one",
    set: () => command("Linked threads…"),
    says: ["select: ibexes"],
  },
  {
    name: "the threads of a pull request",
    set: async () => {
      ctx.fake!.setVcsStatus(vcsStatus());
      openPullRequest(ctx, 12);
      const linked = {
        id: ids[PLAN],
        projectId: "p",
        title: PLAN,
        archivedAt: null,
        settled: false,
      };
      ctx.fake!.override("linkedThreads", async () => ({ threads: [linked] }) as never);
      await command("Pull request actions…");
      await choose("#12");
      await choose("Continue in a thread…");
    },
    says: ["select: quokka"],
  },
  {
    name: "the storage page",
    set: async () => {
      const config = await ctx.fake!.client.getServerConfig();
      const capabilities = { ...config.environment?.capabilities, storageCleanup: true };
      ctx.fake!.override(
        "getServerConfig",
        async () => ({ ...config, environment: { ...config.environment, capabilities } }) as never,
      );
      ctx.fake!.settings.on("hal-c2.readSettings", () => ({ settings: {}, version: 1 }));
      ctx.fake!.settings.on("hal-c2.deleteStorageNow", () => ({
        entries: [{ outcome: "kept", path: "/work/idle", threadTitle: PLAN, bytes: 0 }],
        bytesRecovered: 0,
      }));
      await command("Storage");
      await chooseRow(ctx, "Delete now");
    },
    says: ["settingsSection: quokka"],
  },
  {
    name: "the destinations of a scheduled task",
    set: async () => {
      await command("Scheduled Tasks");
      await chooseRow(ctx, "+ New task");
      await chooseRow(ctx, "Destination");
    },
    says: ["settingsSection: quokka"],
  },
  {
    name: "the history of a page",
    set: async () => {
      const mc = fakeSpaceMc({
        cwdOf: () => null,
        titleOf: () => PLAN,
        agentThreadId: () => ids[PLAN]!,
        hasProject: () => true,
      });
      const { space } = mc.run("space.create", { name: "Research" });
      const by = { type: "agent", threadId: ids[PLAN] } as never;
      mc.run("space.page.create", { spaceId: space.id, title: "Roadmap" }, by);
      mc.attach(ctx.fake!.settings);
      const press = async (...keys: string[]) => {
        for (const key of keys) {
          await pressKey(ctx, key);
          await settle(ctx);
        }
      };
      await press("Ctrl+X", "p");
      ctx.host!.dispatch("space.select", { key: `space:${space.id}` });
      await press("Enter", "Enter", "h");
    },
    says: ["space: quokka"],
  },
];

describe("with hiding switched on, nothing published names a hidden thread:", () => {
  const cases = STATES.map((each) => [each.name, each] as const);
  it.each(cases)("%s", async (_name, { set, says, shows, later }) => {
    const gone = async () => {
      await expectNone();
      expect(shows?.() ?? null).toBeNull();
    };
    await set();
    await settle(ctx);
    // It is there to be found.
    const before = published();
    expect(before).not.toEqual([]);
    for (const said of says) expect(before).toContain(said);
    if (shows) expect(shows()).toBeTruthy();
    await hide(true);
    await gone();
    await later?.();
    await gone();
  });
});

// The header's "Open". One that stops leaking fails here: it moves up to `STATES`.
const LEAKS: ReadonlyArray<State> = [
  {
    name: "a flow's runs, which a hidden thread's alert or turn started",
    set: async () => {
      const flows = fakeFlows(ctx.fake!.settings);
      const flow = flows.add("Digest");
      const node = flows.addNode(flow, "Filter");
      const nodes = [{ nodeId: node, status: "completed", preview: RESULT, error: null }];
      flows.run(flow, {
        id: "run-1",
        status: "running",
        summary: `${PLAN} (completed)`,
        nodes,
      } as never);
      await command("Open flows");
      await chooseRow(ctx, "Digest");
    },
    says: ["settingsSection: quokka"],
  },
  {
    name: "the issue tracker's runs, whose threads have their titles",
    set: async () => {
      const { settings } = ctx.fake!;
      const run = {
        id: "r1",
        status: "failed",
        action: "followUp",
        title: PLAN,
        summary: RESULT,
        error: null,
      };
      settings.pluginsOf = () =>
        [{ id: "issue-tracker", enabled: true, status: "running" }] as never;
      settings.on("plugins.call", () => ({ repositories: ["acme/api"], issues: [], runs: [run] }));
      settings.emitPlugins("");
      await settle(ctx);
      await command("Issue queue…");
    },
    later: () => command("Issue queue…"),
    says: ["select: quokka"],
  },
  {
    name: "why a scheduled task's run failed",
    set: async () => {
      const { settings } = ctx.fake!;
      const error = `${PLAN} is moving to laptop. Send the message once it has arrived.`;
      settings.on("scheduledTasks.list", () => ({ tasks: [TASK] }));
      settings.on("scheduledTasks.listWebhookDeliveries", () => ({
        deliveries: [
          {
            id: "d1",
            receivedAt: "2026-07-15T11:00:00.000Z",
            outcome: "accepted",
            trigger: "scheduled",
            detail: null,
            status: "failed",
            error,
          },
        ],
      }));
      await command("Scheduled Tasks");
      await chooseRow(ctx, TASK.title);
    },
    says: ["settingsSection: quokka"],
  },
];

describe("a leak known to be open:", () => {
  it.each(LEAKS.map((each) => [each.name, each] as const))(
    "%s",
    async (_name, { set, says, later }) => {
      await set();
      await settle(ctx);
      for (const said of says) expect(published()).toContain(said);
      await hide(true);
      await later?.();
      expect(published()).not.toEqual([]);
    },
  );
});

it("a message already sent in a conversation that is shown stays as it was written", async () => {
  await detail(OPEN, { messages: [message("m1", "user", `Compare it with ${PLAN}`, 0)] });
  await hide(true);
  expect(published()).toEqual(["timeline: quokka"]);
});
