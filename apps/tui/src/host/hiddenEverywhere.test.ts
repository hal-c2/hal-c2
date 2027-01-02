// Nothing the host publishes names a hidden thread. Each state below puts words found nowhere else
// (titles, questions, what a subagent was asked and said) where the user can read them; hiding is
// switched on, and then every key the host publishes, and the screen, is searched for them. The
// terminal's notifications are the `notifications` key, its alerts being in-app only, and it sets no
// window title: `page` and `status` are all there is of one.
//
// What stays, on purpose: the messages and the agent's own calls in a conversation that is shown.
// A new surface that can name a thread gets a state here.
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
const WORDS = [PLAN, PLAN_AGENT, PLAN_CHAT, AGENT, CHAT, AWAY, OLD, QUESTION, PROMPT, RESULT].map(
  (text) => /[a-z]{6,}/i.exec(text.replace("Count the ", ""))![0].toLowerCase(),
);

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
  ctx.hostOptions = { environmentId: () => "env-here", ...ctx.hostOptions } as never;
  await ui(ctx);
  await hide(false);
  await selectThread(ctx, OPEN);
  await detail(OPEN);
});
afterEach(async () => {
  for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

interface State {
  readonly name: string;
  /** Puts it there. Every word in `says` is then published somewhere beside the thread list. */
  readonly set: () => Promise<unknown>;
  readonly says: ReadonlyArray<string>;
  /** What is shown for it without a word of it, and has to go too. */
  readonly shows?: () => unknown;
  /** What still happens once it is hidden. */
  readonly then?: () => Promise<unknown>;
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
    then: () => asks(PLAN, "approval"),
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
    then: () => asks(AGENT, kind),
  })),
  ...(["approval", "input", "secret"] as const).map((kind): State => ({
    name: `what the hidden thread on screen asks (${kind})`,
    set: async () => {
      await selectThread(ctx, PLAN);
      await asks(PLAN, kind);
    },
    says: ["page: quokka", kind === "approval" ? "approvals: capybara" : "userInput: capybara"],
    then: () => asks(PLAN, kind),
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
      const task = { childThreadId: ids[AGENT], title: AGENT, prompt: PROMPT, result: RESULT };
      await detail(OPEN, {
        subagents: [
          {
            id: "task-1",
            driver: "codex",
            model: null,
            status: "completed",
            progress: null,
            stop: null,
            startedAt: null,
            completedAt: null,
            updatedAt: "2026-07-15T11:00:00.000Z",
            ...task,
          },
        ],
        messages: [message("m1", "user", "go", 0)],
        activities: [
          activity("a1", 1, {
            summary: `${AGENT} finished`,
            payload: {
              title: `${AGENT} finished`,
              detail: RESULT,
              icon: "subagent",
              status: "completed",
              childThreadId: ids[AGENT],
              turnItem: { type: "subagent", ...task },
            },
          } as never),
        ],
      });
      ctx.host!.dispatch("rightPanel.open", { id: "agents" });
    },
    says: ["agents: ibexes", "timeline: okapis"],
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
    then: () => patch(OPEN, { updatedAt: "2026-07-15T11:59:00.000Z" }),
  },
  ...(
    [
      ["ends", () => held.resolve(moved())],
      ["is refused", () => held.reject(new Error(`${PLAN} is running. Stop it first.`))],
      [
        "asks",
        () =>
          held.resolve({ status: "confirm", message: `${PLAN} leaves files behind.`, notes: [] }),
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
    then: async () => {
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
    then: () => command("Show status history"),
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
    then: async () => {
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
  it.each(cases)("%s", async (_name, { set, says, shows, then }) => {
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
    await then?.();
    await gone();
  });
});

it("a message already sent in a conversation that is shown stays as it was written", async () => {
  await detail(OPEN, { messages: [message("m1", "user", `Compare it with ${PLAN}`, 0)] });
  await hide(true);
  expect(published()).toEqual(["timeline: quokka"]);
});
