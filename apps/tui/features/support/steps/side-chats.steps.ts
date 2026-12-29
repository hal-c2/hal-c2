// threads/side-chats.feature in the terminal: the thread and its side chat as a pair on screen,
// against an MC that forks one as HalC2.Orchestration.Fork does. Rows and threads go through the
// client's own adapter, so a side chat is only what its thread's row says it is.
import { expect } from "bun:test";
import type { OrchestrationV2ThreadShell, ThreadId } from "@hal-c2/contracts";

import { presentTuiShell } from "../../../src/orchestrationV2Adapter.ts";
import type { TuiSideChatState } from "../../../src/host/sideChats.ts";
import { runtimeModeLabel } from "../../../src/controls.ts";
import { step } from "../../steps.ts";
import { project, thread as baseThread } from "../fakeClient.ts";
import { contextMenu, listedTitles, palette, statusText, threadRows } from "../threadUi.ts";
import { hostState, plain, recorded } from "../threadWorld.ts";
import {
  addItem,
  mcThreadRow,
  NOW_MS,
  settleRun,
  startRun,
  sync,
  time,
  type TurnWorld,
} from "../turnWorld.ts";
import {
  boot,
  clickObject,
  findObject,
  geometry,
  pasteBytes,
  pressKey,
  resize,
  settle,
  snapshot,
  typeText,
  useClient,
} from "../world.ts";
import { composer, PNG, prepareHost } from "./composer.steps.ts";
import { FALLBACK_PROVIDERS, GPT55, HAIKU } from "../fallbackWorld.ts";
import { formatAssistantCitationLink } from "../../../src/citation.ts";
import { chooseInPicker, runPaletteCommand, select } from "./controls.steps.ts";

interface ChatWorld extends TurnWorld {
  threadBecomes?: (what: string) => Promise<void>;
  /** "Plan billing", which the pair is about. */
  main: TurnWorld;
  /** Its side chats, by id, as the MC has them. */
  chats: Map<string, TurnWorld>;
  /** The MC says whether it has side chats at all. */
  sayConfig: (sideChats: boolean) => void;
  /** What each side chat waits on the user for. */
  asks: Map<string, string>;
  refusesDelete?: boolean;
}

const QUESTION = "why add clamp next to sum?";
const side = (ctx: ChatWorld) => hostState(ctx, "sideChat") as TuiSideChatState | null;
const page = (ctx: ChatWorld) => hostState(ctx, "page") as { threadId?: string };
const shownText = (rows: ReadonlyArray<{ readonly lines: ReadonlyArray<{ text: never }> }>) =>
  rows.flatMap((row) => row.lines.map((line) => plain(line.text))).join("\n");
const paneText = (ctx: ChatWorld) => shownText((side(ctx)?.pane?.rows ?? []) as never);
const shown = (ctx: ChatWorld) => shownText(hostState(ctx, "timeline").items);
/** Where a pane that is shown starts on the screen. */
const leftOf = (ctx: ChatWorld, name: string) => {
  const object = findObject(ctx, name);
  expect(geometry(object).visible).toBe(true);
  return (object as unknown as { renderable: { x: number } }).renderable.x;
};
const newestChat = (ctx: ChatWorld) => [...ctx.chats.values()].at(-1)!;

/** The thread list as the MC sends it: a side chat only on the row of its thread. */
function emitList(ctx: ChatWorld) {
  const running = ctx.main.turns!.runs.some((run) => run.status === "running");
  const chats = [...ctx.chats].map(([id, chat]) => ({
    threadId: id as ThreadId,
    title: chat.thread!.title,
    createdAt: time(NOW_MS),
    pendingRuntimeRequests: ctx.asks.has(id)
      ? [{ id: `ask-${id}`, kind: ctx.asks.get(id), createdAt: time(NOW_MS) }]
      : [],
  }));
  const threads = ctx.main.turns!.runs.length
    ? [
        mcThreadRow(ctx.main, {
          ...(running ? {} : { activeRunId: null, activityRunStatus: null }),
          ...(chats.length > 0 ? { sideChats: chats } : {}),
        }),
      ]
    : [
        {
          ...mcThreadRow(
            {
              ...ctx.main,
              turns: {
                ...ctx.main.turns!,
                runs: [{ requestedAt: null, startedAt: null, completedAt: null }],
              },
            },
            {},
          ),
          latestUserMessageAt: null,
          latestRunId: null,
          activeRunId: null,
          activityRunStatus: null,
          status: "idle",
        } as OrchestrationV2ThreadShell,
      ];
  ctx.fake!.emitShell(
    presentTuiShell({
      snapshotSequence: 1,
      projects: [project],
      threads,
      archivedThreads: [],
    } as never),
  );
}

/** Forks as the MC does: what the thread had finished, on what it runs unless told otherwise. */
function fork(ctx: ChatWorld, runs: Record<string, unknown> = {}): ThreadId {
  const { thread, turns } = ctx.main;
  const id = `side-${ctx.chats.size + 1}`;
  const finished = turns!.runs.filter((run) => run.status === "completed");
  const kept = (entry: Record<string, unknown>) => finished.some((run) => run.id === entry.runId);
  const chat: TurnWorld = {
    ...ctx,
    thread: { ...thread!, id: id as never, title: `${thread!.title} side chat` },
    turns: {
      ...turns!,
      runs: [...finished],
      items: turns!.items.filter(kept),
      messages: turns!.messages.filter(kept),
      requests: [],
      thread: {
        ...turns!.thread,
        ...runs,
        lineage: {
          rootThreadId: thread!.id,
          parentThreadId: thread!.id,
          relationshipToParent: "fork",
          sideChat: true,
        },
        forkedFrom: { type: "run", threadId: thread!.id, runId: finished.at(-1)?.id },
      },
    },
  };
  ctx.chats.set(id, chat);
  return id as ThreadId;
}

/** Whatever changed on the MC is sent to the client, also while it waits for an answer. */
async function push(ctx: ChatWorld) {
  await sync(ctx.main);
  for (const chat of ctx.chats.values()) await sync(chat);
  emitList(ctx);
}
async function tell(ctx: ChatWorld) {
  await push(ctx);
  await settle(ctx);
}

step("a connected environment with the thread {string}", async (ctx: ChatWorld, title: string) => {
  ctx.columns = 170;
  ctx.chats = new Map();
  ctx.asks = new Map();
  prepareHost(ctx as never);
  const client = useClient(ctx, { providers: FALLBACK_PROVIDERS });
  // As its MC keeps the pick with the message that carries it, not before.
  ctx.thread = { ...baseThread(), title, modelSelection: GPT55 };
  client.override("subscribeConfig", (onConfig) => {
    ctx.sayConfig = (sideChats) =>
      onConfig({ environment: { capabilities: sideChats ? { sideChats } : {} } } as never);
    ctx.sayConfig(true);
    return () => {};
  });
  client.override("startSideChat", async (_threadId, runs) => {
    const id = fork(ctx, runs);
    await push(ctx);
    return id;
  });
  client.override("sendReply", async (to, text, _files, model) => {
    const chat = ctx.chats.get(to.id);
    if (!chat) return undefined;
    if (model) chat.turns!.thread = { ...chat.turns!.thread, modelSelection: model };
    await startRun(chat);
    chat.turns!.messages.at(-1)!.text = text;
    await push(ctx);
    return undefined;
  });
  client.override("deleteThread", async (id) => {
    if (ctx.refusesDelete) throw new Error("The side chat is being written to.");
    ctx.chats.delete(id);
    if (id === ctx.main.thread!.id)
      ctx.fake!.emitShell({ ...ctx.fake!.latestShell(), threads: [] });
    else emitList(ctx);
  });
  for (const [method, key] of [
    ["setRuntimeMode", "runtimeMode"],
    ["setInteractionMode", "interactionMode"],
  ] as const) {
    client.override(method, (async (id: string, mode: string) => {
      const at = ctx.chats.get(id) ?? ctx.main;
      at.turns!.thread = { ...at.turns!.thread, [key]: mode };
      await push(ctx);
      return undefined;
    }) as never);
  }
  await boot(ctx);
  client.connect();
  ctx.main = { ...ctx, thread: ctx.thread } as TurnWorld;
  // It answered once, and works on the next thing.
  await startRun(ctx.main, 600);
  await addItem(ctx.main, "assistant_message", { text: "Billing goes through the ledger." });
  await settleRun(ctx.main, "completed", 60);
  await startRun(ctx.main, 30);
  emitList(ctx);
  ctx.host!.dispatch("thread.open", { key: `local:${ctx.thread.id}` });
  await tell(ctx);
  expect(page(ctx).threadId).toBe(ctx.thread.id);
});

/** Types into the prompt and sends it, as "the user sends {string} in {string}" does. */
async function ask(ctx: ChatWorld, text: string) {
  await typeText(ctx, text);
  await settle(ctx);
  if (select(ctx).open) await pressKey(ctx, "Escape");
  expect(composer(ctx).text).toBe(text);
  await pressKey(ctx, "Enter");
  await settle(ctx);
}

async function settleMain(ctx: ChatWorld) {
  if (ctx.main.turns!.runs.at(-1)?.status === "running") await settleRun(ctx.main, "completed", 20);
  await tell(ctx);
}

/** What the thread itself was asked: nothing, whatever its side chats are. */
const toMain = (ctx: ChatWorld) =>
  recorded(ctx, "sendReply").filter(([to]) => (to as { id: string }).id === ctx.main.thread!.id);

/** Opens the "/" menu and the palette: whether they, and the leader's key, offer a side chat. */
async function offers(ctx: ChatWorld) {
  await pressKey(ctx, "Ctrl+K");
  const inPalette = palette(ctx).commands.some(({ title }) => title === "Side chat");
  await pressKey(ctx, "Escape");
  await typeText(ctx, "/");
  await settle(ctx);
  const inMenu = select(ctx).options.filter(({ label }) => /^\/(side|btw)$/.test(label)).length;
  if (select(ctx).open) await pressKey(ctx, "Escape");
  await pressKey(ctx, "Backspace");
  expect(composer(ctx).text).toBe("");
  return { inPalette, inMenu };
}

// --- opening one ------------------------------------------------------------------------------

step(
  "the user chooses {string} where new tabs are opened in {string}",
  async (ctx: ChatWorld, title: string, thread: string) => {
    expect(ctx.main.thread!.title).toBe(thread);
    expect(await offers(ctx)).toEqual({ inPalette: true, inMenu: 2 });
    await runPaletteCommand(ctx, title);
  },
);

step(
  "a side chat of {string} opens beside it with its own composer",
  async (ctx: ChatWorld, title: string) => {
    const [id] = [...ctx.chats.keys()];
    expect(recorded(ctx, "startSideChat").map(([from]) => from)).toEqual([ctx.main.thread!.id]);
    expect(page(ctx).threadId).toBe(id);
    // The question went to the side chat, without the word that asks for one.
    const asked = recorded(ctx, "sendReply").map(([to, text]) => [(to as { id: string }).id, text]);
    expect(asked).toEqual(
      ctx.dispatched!.some(({ action }) => action === "sideChat.new") ? [] : [[id, QUESTION]],
    );
    const screen = await snapshot(ctx);
    // The thread keeps its place to the left, and its row the only one in the list.
    expect(leftOf(ctx, "sideChatPane")).toBeLessThan(leftOf(ctx, "conversationPane"));
    expect(side(ctx)!.pane!.title).toBe(title);
    expect(screen).toContain(`Side chat of “${title}” · F6 back · ^X z close`);
    expect(listedTitles(ctx)).toEqual([title]);
    // What is typed here is the side chat's draft, and F6 finds the thread's prompt as it was.
    await typeText(ctx, "and mean?");
    await pressKey(ctx, "F6");
    expect(page(ctx).threadId).toBe(ctx.main.thread!.id);
    expect(composer(ctx).text).toBe("");
    await snapshot(ctx);
    expect(leftOf(ctx, "sideChatPane")).toBeGreaterThan(leftOf(ctx, "conversationPane"));
    // Too narrow for two, the one with the prompt has the view, and the same key goes between.
    await resize(ctx, 100);
    await settle(ctx);
    expect(side(ctx)!.pane).toBeNull();
    expect(await snapshot(ctx)).toContain("F6 to it");
    await pressKey(ctx, "F6");
    expect(page(ctx).threadId).toBe(id);
    expect(composer(ctx).text).toBe("and mean?");
    await resize(ctx, 170);
    await settle(ctx);
  },
);

step("{string} keeps running", async (ctx: ChatWorld, title: string) => {
  expect(ctx.main.thread!.title).toBe(title);
  expect(toMain(ctx)).toEqual([]);
  expect(recorded(ctx, "interrupt")).toEqual([]);
  // What it does goes on beside the side chat.
  await addItem(ctx.main, "assistant_message", { text: "The ledger has a clamp now." });
  await settle(ctx);
  expect(side(ctx)!.pane!.state).toContain("Working");
  expect(paneText(ctx)).toContain("The ledger has a clamp now.");
  expect(await snapshot(ctx)).toContain("The ledger has a clamp now.");
  // A click on it writes there, as F6 does.
  await clickObject(ctx, "sideChatPaneTitle");
  expect(page(ctx).threadId).toBe(ctx.main.thread!.id);
});

// --- where there is none -----------------------------------------------------------------------

const waitingRun = { workspacePreparation: { type: "worktree" }, startedAt: null };

step(
  /^(a side chat|a subagent's thread, local or delegated from another MC|a thread whose worktree is still being set up|a thread on an MC that does not support side chats)$/,
  async (ctx: ChatWorld, place: string) => {
    if (place === "a side chat") {
      ctx.host!.dispatch("sideChat.new");
      await settle(ctx);
      expect(page(ctx).threadId).toBe("side-1");
    } else if (place.startsWith("a subagent")) {
      // Its parent is on another MC, so no row here has that id.
      ctx.main.turns!.thread = {
        lineage: {
          rootThreadId: "elsewhere",
          parentThreadId: "elsewhere",
          relationshipToParent: "subagent",
        },
      };
    } else if (place.includes("worktree")) {
      const { runs } = ctx.main.turns!;
      runs.splice(0, runs.length, { ...runs[0], ...waitingRun, status: "preparing" });
    } else {
      // The MC that answers now is an older one.
      ctx.sayConfig(false);
    }
    await tell(ctx);
  },
);

step("the user is not offered a side chat", async (ctx: ChatWorld) => {
  const before = recorded(ctx, "startSideChat").length;
  expect(await offers(ctx)).toEqual({ inPalette: false, inMenu: 0 });
  // Nor does the key make one.
  await pressKey(ctx, "Ctrl+X");
  await pressKey(ctx, "t");
  await settle(ctx);
  expect(recorded(ctx, "startSideChat")).toHaveLength(before);
});

step("{string} has no message yet", async (ctx: ChatWorld, title: string) => {
  expect(ctx.main.thread!.title).toBe(title);
  Object.assign(ctx.main.turns!, { runs: [], items: [], messages: [] });
  await tell(ctx);
  ctx.thread = ctx.main.thread!;
});

step("the user is told why a side chat cannot start", async (ctx: ChatWorld) => {
  const why = "Plan billing has no messages yet. Send it one before starting a side chat.";
  expect(statusText(ctx)).toBe(`No side chat: ${why}`);
  expect(composer(ctx).notice).toBe(`Not sent: ${why}`);
  // The question stays to be asked once the thread has a message.
  expect(composer(ctx).text).toBe(`/side ${QUESTION}`);
});

step("nothing is sent to {string}", (ctx: ChatWorld, title: string) => {
  expect(ctx.main.thread!.title).toBe(title);
  expect(recorded(ctx, "sendReply")).toEqual([]);
  expect(recorded(ctx, "startSideChat")).toEqual([]);
});

step(
  "the draft of {string} holds {string} and an image",
  async (ctx: ChatWorld, _title: string, text: string) => {
    await typeText(ctx, text);
    await settle(ctx);
    if (select(ctx).open) await pressKey(ctx, "Escape");
    await pasteBytes(ctx, PNG, "image/png");
    await settle(ctx);
    expect(composer(ctx).attachments).toHaveLength(1);
  },
);

step("the user is told a side chat takes text only", (ctx: ChatWorld) => {
  expect(statusText(ctx)).toContain("a side chat takes text only");
  expect(recorded(ctx, "startSideChat")).toEqual([]);
  expect(recorded(ctx, "sendReply")).toEqual([]);
});

step("the draft keeps the image", (ctx: ChatWorld) => {
  expect(composer(ctx).text).toBe("/side what is this?");
  expect(composer(ctx).attachments).toHaveLength(1);
});

step(
  "a thread had an earlier worktree setup abandoned before a later run completed",
  async (ctx: ChatWorld) => {
    const [first, last] = ctx.main.turns!.runs;
    Object.assign(first!, waitingRun, { status: "failed" });
    Object.assign(last!, { status: "failed", ...waitingRun });
    await tell(ctx);
    expect((await offers(ctx)).inPalette).toBe(false);
    await startRun(ctx.main, 20);
    await settleRun(ctx.main, "completed", 10);
    await tell(ctx);
  },
);

step("the user opens a side chat beside that thread", (ctx: ChatWorld) =>
  runPaletteCommand(ctx, "Side chat"),
);

step("the side chat opens normally", (ctx: ChatWorld) => {
  expect(page(ctx).threadId).toBe("side-1");
  expect(side(ctx)!.pane!.title).toBe(ctx.main.thread!.title);
});

// --- what it runs on ---------------------------------------------------------------------------

const MODES = {
  "full access": "full-access",
  "auto-accept edits": "auto-accept-edits",
  supervised: "approval-required",
} as const;
type Mode = keyof typeof MODES;

async function pickMode(ctx: ChatWorld, mode: Mode) {
  await pressKey(ctx, "Ctrl+O");
  await chooseInPicker(ctx, runtimeModeLabel(MODES[mode]));
}

step(
  /^"([^"]*)" runs in (full access|auto-accept edits|supervised)$/,
  async (ctx: ChatWorld, title: string, mode: Mode) => {
    expect(ctx.main.thread!.title).toBe(title);
    ctx.main.turns!.thread = { runtimeMode: MODES[mode] };
    await tell(ctx);
  },
);

step("the user asks a side chat of it a question", (ctx: ChatWorld) =>
  ask(ctx, `/btw ${QUESTION}`),
);

const expectFirstTurn = (ctx: ChatWorld, mode: Mode) => {
  const { thread, turns } = newestChat(ctx);
  expect(page(ctx).threadId).toBe(thread!.id);
  expect(turns!.runs.at(-1)!.status).toBe("running");
  expect(thread!.runtimeMode).toBe(MODES[mode]);
  expect(composer(ctx).runtimeModeLabel).toBe(runtimeModeLabel(MODES[mode]));
};

step(
  /^the side chat's first turn runs in (full access|auto-accept edits|supervised)$/,
  expectFirstTurn,
);

step(
  "changing the permission mode of {string} later leaves the side chat's own",
  async (ctx: ChatWorld, title: string) => {
    const own = composer(ctx).runtimeMode;
    await pressKey(ctx, "F6");
    expect(ctx.main.thread!.title).toBe(title);
    const next: Mode = own === "approval-required" ? "full access" : "supervised";
    await pickMode(ctx, next);
    expect(recorded(ctx, "setRuntimeMode")).toEqual([[ctx.main.thread!.id, MODES[next]]]);
    expect(composer(ctx).runtimeMode).toBe(MODES[next]);
    await pressKey(ctx, "F6");
    expect(composer(ctx).runtimeMode).toBe(own);
  },
);

step("a side chat of {string} runs in full access", async (ctx: ChatWorld, title: string) => {
  expect(ctx.main.thread!.title).toBe(title);
  await ask(ctx, `/side ${QUESTION}`);
  await settleRun(newestChat(ctx), "completed", 5);
  expect(composer(ctx).runtimeMode).toBe("full-access");
});

step("the user switches the side chat to supervised", (ctx: ChatWorld) =>
  pickMode(ctx, "supervised"),
);

step("the side chat's next turn asks before it acts", async (ctx: ChatWorld) => {
  await ask(ctx, "now try it");
  expect(recorded(ctx, "setRuntimeMode")).toEqual([[page(ctx).threadId, "approval-required"]]);
  expect(recorded(ctx, "sendReply").at(-1)!.slice(0, 2)).toMatchObject([
    { id: page(ctx).threadId, runtimeMode: "approval-required" },
    "now try it",
  ]);
  // What it asks shows on the thread, which waits for nothing itself, and is answered here.
  const id = page(ctx).threadId!;
  ctx.asks.set(id, "command");
  await tell(ctx);
  await pressKey(ctx, "F6");
  const row = (await snapshot(ctx)).split("\n");
  expect(row.some((line) => line.includes("Side chat needs approval"))).toBe(true);
  expect(threadRows(ctx).map(({ thread }) => thread.statusLabel)[0]).toStartWith("Working");
  expect(composer(ctx).childRequest).toMatchObject({
    open: "Review",
    payload: { key: `local:${id}` },
  });
});

step("{string} stays in full access", async (ctx: ChatWorld, title: string) => {
  expect(ctx.main.thread!.title).toBe(title);
  expect(page(ctx).threadId).toBe(ctx.main.thread!.id);
  expect(composer(ctx).runtimeMode).toBe("full-access");
});

// --- the settings the composer holds ----------------------------------------------------------

const pick = async (ctx: ChatWorld, key: string, label: string) => {
  await pressKey(ctx, key);
  await chooseInPicker(ctx, label);
};
const withEffort = (model: { instanceId: string; model: string }, id: string, value: string) => ({
  ...model,
  options: [{ id, value }],
});
const HAIKU_LOW = withEffort(HAIKU, "effort", "low");

step(
  /^"([^"]*)" last ran in full access on "GPT-5.5" with high effort$/,
  async (ctx: ChatWorld, title: string) => {
    expect(ctx.main.thread!.title).toBe(title);
    ctx.main.turns!.thread = {
      runtimeMode: "full-access",
      modelSelection: withEffort(GPT55, "reasoningEffort", "high"),
    };
    await tell(ctx);
    expect(
      composer(ctx)
        .footer.model.chunks.map(({ text }) => text)
        .join(""),
    ).toContain("GPT-5.5");
  },
);

step(
  /^the user switched its composer to supervised, "Haiku" and low effort without sending$/,
  async (ctx: ChatWorld) => {
    await pickMode(ctx, "supervised");
    await pick(ctx, "Ctrl+Shift+M", "Haiku");
    await pick(ctx, "Ctrl+Shift+E", "Low");
    expect(recorded(ctx, "sendReply")).toEqual([]);
    // The model is the prompt's alone so far: the thread still runs the other.
    expect(ctx.main.thread!.modelSelection.model).toBe("gpt-5.5");
  },
);

step(
  /^the side chat's first turn runs in supervised on "Haiku" with low effort$/,
  (ctx: ChatWorld) => {
    expectFirstTurn(ctx, "supervised");
    expect(newestChat(ctx).thread!.modelSelection).toEqual(HAIKU_LOW as never);
    expect(composer(ctx)).toMatchObject({ selectedModel: "haiku", effort: "low" });
  },
);

step("the latest turn of {string} ran on {string}", async (ctx: ChatWorld, title, model) => {
  expect([title, model]).toEqual([ctx.main.thread!.title, "GPT-5.5"]);
  ctx.main.turns!.thread = { modelSelection: GPT55 };
  await settleMain(ctx);
});

/** A message as the MC lists it, with the change of model it noted on it, if any. */
const listed = (ctx: ChatWorld, text: string, selectionChange?: string) =>
  addItem(newestChat(ctx), "user_message", {
    messageId: newestChat(ctx).turns!.messages.at(-1)!.id,
    inputIntent: "turn_start",
    text,
    ...(selectionChange ? { selectionChange } : {}),
  });

step("the user asks a side chat of it a question on {string}", async (ctx: ChatWorld, model) => {
  await pick(ctx, "Ctrl+Shift+M", model);
  await ask(ctx, `/side ${QUESTION}`);
  await listed(ctx, QUESTION);
});

step("the side chat's first message shows no change of model", async (ctx: ChatWorld) => {
  // No pick rides on it either: the side chat was made on that model.
  expect(recorded(ctx, "sendReply")[0]![3]).toBeUndefined();
  expect(newestChat(ctx).thread!.modelSelection.model).toBe("haiku");
  await settle(ctx);
  expect(shown(ctx)).toContain(QUESTION);
  expect(shown(ctx)).not.toContain("Haiku → ");
  expect(shown(ctx)).not.toContain(" → Haiku");
});

step(
  "a later side chat message on another model shows the change from the side chat's own turn",
  async (ctx: ChatWorld) => {
    await settleRun(newestChat(ctx), "completed", 5);
    await pick(ctx, "Ctrl+Shift+M", "Tiny");
    await ask(ctx, "and mean?");
    expect(recorded(ctx, "sendReply")[1]![3]).toMatchObject({ model: "tiny" });
    await listed(ctx, "and mean?", "Haiku → Tiny");
    await settle(ctx);
    expect(shown(ctx)).toContain("Haiku → Tiny");
  },
);

step("a parent thread has prior turns and is currently running a turn", (ctx: ChatWorld) => {
  expect(ctx.main.turns!.runs.map(({ status }) => status)).toEqual(["completed", "running"]);
});

step("the user starts a side chat on the same model", (ctx: ChatWorld) =>
  ask(ctx, `/side ${QUESTION}`),
);

step(
  "the side chat inherits the parent's history without showing a same-model context handoff row",
  (ctx: ChatWorld) => {
    expect(newestChat(ctx).thread!.modelSelection).toEqual(ctx.main.thread!.modelSelection);
    expect(shown(ctx)).toContain("Billing goes through the ledger.");
    expect(shown(ctx)).toContain(QUESTION);
    expect(shown(ctx).toLowerCase()).not.toContain("handoff");
  },
);

// --- bringing it back --------------------------------------------------------------------------

step("a side chat of {string} has finished answering", async (ctx: ChatWorld, title: string) => {
  expect(ctx.main.thread!.title).toBe(title);
  await ask(ctx, `/side ${QUESTION}`);
  const chat = newestChat(ctx);
  await addItem(chat, "assistant_message", { text: "It keeps the sum in range." });
  await settleRun(chat, "completed", 5);
  await tell(ctx);
});

const canBringBack = async (ctx: ChatWorld) => {
  await pressKey(ctx, "Ctrl+K");
  const offered = palette(ctx).commands.some(({ title }) => title === "Bring back the side chat");
  await pressKey(ctx, "Escape");
  ctx.host!.dispatch("thread.title.menu", { x: 90, y: 3 });
  const item = contextMenu(ctx)!.items.find(({ label }) => label === "Bring back")!;
  await pressKey(ctx, "Escape");
  expect(!item.disabled).toBe(offered);
  return offered;
};

step("{string} is not running", async (ctx: ChatWorld, title: string) => {
  expect(ctx.main.thread!.title).toBe(title);
  // Until its turn ends there is no bringing anything back into it.
  expect(await canBringBack(ctx)).toBe(false);
  ctx.host!.dispatch("sideChat.bringBack");
  expect(statusText(ctx)).toBe(
    "“Plan billing” is running. Bring the side chat back once it is done.",
  );
  await settleMain(ctx);
  expect(await canBringBack(ctx)).toBe(true);
});

step("the user chooses {string} in the side chat", async (ctx: ChatWorld, label: string) => {
  expect(recorded(ctx, "mergeThreadBack")).toEqual([]);
  ctx.host!.dispatch("thread.title.menu", { x: 90, y: 3 });
  await settle(ctx);
  const items = contextMenu(ctx)!.items;
  for (let at = 0; at < items.findIndex((item) => item.label === label); at += 1)
    await pressKey(ctx, "Down");
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step(
  "the side chat's work goes with the next message of {string}",
  async (ctx: ChatWorld, title: string) => {
    const [[chat, own]] = [...ctx.chats] as [[string, TurnWorld]];
    const answered = own.turns!.runs.at(-1)!.id;
    expect(recorded(ctx, "mergeThreadBack")).toEqual([[chat, ctx.main.thread!.id, answered]]);
    expect(page(ctx).threadId).toBe(ctx.main.thread!.id);
    expect(statusText(ctx)).toBe(`The next message to “${title}” has what the side chat did.`);
  },
);

step(
  "while {string} runs, {string} is unavailable and the MC refuses it",
  async (ctx: ChatWorld, _title: string, _label: string) => {
    await startRun(ctx.main, 0);
    await tell(ctx);
    await pressKey(ctx, "F6");
    expect(await canBringBack(ctx)).toBe(false);
    ctx.host!.dispatch("sideChat.bringBack");
    await settle(ctx);
    expect(recorded(ctx, "mergeThreadBack")).toHaveLength(1);
    // The MC has the last word when its turn began meanwhile, and its reason is shown.
    await settleMain(ctx);
    ctx.fake!.override("mergeThreadBack", async () => {
      throw new Error("Plan billing is running.");
    });
    ctx.host!.dispatch("sideChat.bringBack");
    await settle(ctx);
    expect(statusText(ctx)).toBe("Failed to bring it back: Plan billing is running.");
    expect(page(ctx).threadId).toBe("side-1");
  },
);

// --- closing, reopening, deleting --------------------------------------------------------------

step("{string} has a side chat the user closed", async (ctx: ChatWorld, title: string) => {
  expect(ctx.main.thread!.title).toBe(title);
  await ask(ctx, `/side ${QUESTION}`);
  await pressKey(ctx, "Ctrl+X");
  await pressKey(ctx, "z");
  await settle(ctx);
  // One with a message stays, though nothing shows it.
  expect(recorded(ctx, "deleteThread")).toEqual([]);
  expect(side(ctx)).toBeNull();
  expect(page(ctx).threadId).toBe(ctx.main.thread!.id);
});

step("the user opens the side chats in the details of {string}", async (ctx: ChatWorld, title) => {
  await runPaletteCommand(ctx, "Linked threads…");
  expect(await snapshot(ctx)).toContain(`threads linked to “${title}”`);
  expect(select(ctx).options.map(({ description }) => description)).toEqual([
    "Side chat · working",
  ]);
});

const besideMain = (ctx: ChatWorld) => {
  expect(page(ctx).threadId).toBe("side-1");
  expect(side(ctx)!.pane!.title).toBe(ctx.main.thread!.title);
};

step("the user can reopen it beside the thread", async (ctx: ChatWorld) => {
  await pressKey(ctx, "Enter");
  await settle(ctx);
  besideMain(ctx);
});

step("reopening the last closed tab reopens it too", async (ctx: ChatWorld) => {
  await runPaletteCommand(ctx, "Close the side chat");
  expect(side(ctx)).toBeNull();
  await runPaletteCommand(ctx, "Reopen a side chat…");
  besideMain(ctx);
});

step("{string} has a side chat", async (ctx: ChatWorld, title: string) => {
  expect(ctx.main.thread!.title).toBe(title);
  await runPaletteCommand(ctx, "Side chat");
  expect(ctx.chats.size).toBe(1);
  // `"Plan billing" is deleted` (threads.steps.ts), as the user does it from its own prompt.
  ctx.threadBecomes = async () => {
    await pressKey(ctx, "F6");
    await runPaletteCommand(ctx, "Delete thread");
    await pressKey(ctx, "y");
    await settle(ctx);
  };
});

step("the user closes it before sending anything", async (ctx: ChatWorld) => {
  // One its MC keeps is still among the thread's side chats, and says why.
  ctx.refusesDelete = true;
  await runPaletteCommand(ctx, "Close the side chat");
  expect(statusText(ctx)).toContain("The side chat is being written to.");
  await runPaletteCommand(ctx, "Reopen a side chat…");
  besideMain(ctx);
  ctx.refusesDelete = false;
  await typeText(ctx, "half a thought");
  await runPaletteCommand(ctx, "Close the side chat");
});

step("the user deletes it from its header", async (ctx: ChatWorld) => {
  await ask(ctx, QUESTION);
  ctx.host!.dispatch("thread.title.menu", { x: 90, y: 3 });
  await settle(ctx);
  // It has no place in the list to pin, settle or snooze, and goes nowhere on its own.
  expect(contextMenu(ctx)!.items.map(({ label }) => label)).toEqual([
    "Find in thread",
    "Bring back",
    "Close side chat",
    "Rename thread",
    "Copy path",
    "Copy thread",
    "Copy thread ID",
    "Copy thread link",
    "Delete",
  ]);
  await pressKey(ctx, "Up");
  await pressKey(ctx, "Enter");
  await pressKey(ctx, "y");
  await settle(ctx);
});

step("the side chat is deleted", async (ctx: ChatWorld) => {
  if (ctx.main.thread!.id === recorded(ctx, "deleteThread").at(-1)![0]) {
    // Its MC deletes them with it: nothing is left here to open.
    expect(ctx.fake!.latestShell().threads).toEqual([]);
    expect(side(ctx)).toBeNull();
    return;
  }
  expect(recorded(ctx, "deleteThread").at(-1)).toEqual(["side-1"]);
  expect(ctx.chats.size).toBe(0);
  expect(side(ctx)).toBeNull();
  expect(page(ctx).threadId).toBe(ctx.main.thread!.id);
  expect(composer(ctx).text).toBe("");
});

// --- a quote, and the button -------------------------------------------------------------------

step("a side chat quotes a paragraph of its parent thread", async (ctx: ChatWorld) => {
  const quoted = ctx.main.turns!.messages.find(({ role }) => role === "assistant")!;
  const text = String(quoted.text);
  await ask(ctx, `/side ${QUESTION}`);
  const chat = newestChat(ctx);
  // The history the side chat was made with is its own copy: the quote is of the thread's.
  chat.turns!.messages.at(-1)!.text = `${formatAssistantCitationLink({
    version: 1,
    environmentId: "env-local",
    threadId: ctx.main.thread!.id,
    messageId: String(quoted.id),
    text,
    start: 0,
    end: text.length,
    prefix: "",
    suffix: "",
  } as never)} ${QUESTION}`;
  await tell(ctx);
});

step("the user chooses Go to source on the quote", async (ctx: ChatWorld) => {
  await runPaletteCommand(ctx, "Open a quote in the conversation…");
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step("the parent thread shows that paragraph", async (ctx: ChatWorld) => {
  expect(page(ctx).threadId).toBe(ctx.main.thread!.id);
  expect(shown(ctx)).toContain("Billing goes through the ledger.");
});

step("the side chat stays open beside it", async (ctx: ChatWorld) => {
  expect(side(ctx)!.pane!.title).toStartWith("Side chat · ");
  expect(geometry(findObject(ctx, "sideChatPane")).visible).toBe(true);
  expect(await snapshot(ctx)).toContain("F6 to write here");
});

step(
  "a thread is currently running a turn with either Steer or Queue mode selected",
  (ctx: ChatWorld) => {
    expect(composer(ctx)).toMatchObject({ isRunning: true, primaryAction: "Stop" });
  },
);

step(
  "the user types a draft starting with {string} or {string}",
  async (ctx: ChatWorld, ...starts: string[]) => {
    const [first, second] = starts;
    await typeText(ctx, `${first}what`);
    await settle(ctx);
    expect(composer(ctx).primaryAction).toBe("Send");
    for (let i = 0; i < `${first}what`.length; i += 1) await pressKey(ctx, "Backspace");
    expect(composer(ctx).primaryAction).toBe("Stop");
    await typeText(ctx, `${second}what`);
    await settle(ctx);
  },
);

step(
  "the submit button shows the normal send arrow rather than the steer or queue icon",
  async (ctx: ChatWorld) => {
    expect(composer(ctx).primaryAction).toBe("Send");
    expect(await snapshot(ctx)).toContain("▸ Send ⏎");
  },
);
