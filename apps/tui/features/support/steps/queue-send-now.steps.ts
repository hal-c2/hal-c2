// composer/queue-and-steer.feature: a queued message offers Send now, Edit and Remove.
import { expect } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import type { TimelineState } from "../../../src/host/timelineState.ts";
import { message, shownText } from "../threadWorld.ts";
import type { World } from "../world.ts";
import { settle } from "../world.ts";
import { pressKey } from "../world.ts";
import { callsTo, updateThread } from "./composer.steps.ts";
import { chooseInPicker, runPaletteCommand } from "./controls.steps.ts";

const timeline = (ctx: World) => ctx.host!.state.get("timeline") as TimelineState;

/** The queued message's id: the run it waits as. */
const runOf = (text: string) => `run-${text}`;

async function queue(ctx: World, texts: string[], running: boolean, held: boolean) {
  await updateThread(
    ctx,
    (detail) =>
      ({
        ...detail,
        session: running
          ? { ...(detail.session as object), status: "running", activeTurnId: "turn-live" }
          : { ...(detail.session as object), status: "idle" },
        messages: [
          ...detail.messages,
          ...texts.map((text, index) =>
            message(`queued-${text}`, "user", text, 5 + index, {
              queued: { runId: runOf(text), position: index + 1, held },
            } as never),
          ),
        ],
        ...(held ? { queueHeld: true } : {}),
      }) as unknown as OrchestrationThread,
  );
}

/** The controls shown with a queued message: label and what a click dispatches. */
function controlsOf(ctx: World, text: string) {
  const items = timeline(ctx).items;
  const at = items.findIndex((item) =>
    item.lines.some((entry) => shownText(entry.text) === text && entry.action === null),
  );
  expect(at).toBeGreaterThanOrEqual(0);
  return (items[at]!.lines.flatMap((entry) => entry.parts ?? []) ?? []).filter(
    (part) => part.action !== "",
  );
}

const labels = (ctx: World, text: string) =>
  controlsOf(ctx, text).map((part) => shownText(part.text));

step("{string} and {string} are queued", async (ctx: World, a: string, b: string) => {
  await queue(ctx, [a, b], true, false);
});

step(
  "{string}, {string} and {string} are queued while a turn runs",
  async (ctx: World, a: string, b: string, c: string) => {
    await queue(ctx, [a, b, c], true, false);
  },
);

step(
  "{string}, {string} and {string} are queued and held, and the turn is no longer running",
  async (ctx: World, a: string, b: string, c: string) => {
    await queue(ctx, [a, b, c], false, true);
  },
);

step("the user looks at {string} in the queue", async (ctx: World, text: string) => {
  await settle(ctx);
  expect(labels(ctx, text).length).toBeGreaterThan(0);
});

step(
  "the user is offered to send {string} now, to edit it and to remove it",
  async (ctx: World, text: string) => {
    expect(labels(ctx, text)).toEqual(["⏩ Send now", "✎ Edit", "✕ Remove"]);
  },
);

step("the user is not offered to move {string} in the queue", async (ctx: World, text: string) => {
  expect(labels(ctx, text).join(" ")).not.toMatch(/\b(move|up|down)\b|↑|↓/i);
});

step(
  "the user is offered to send {string} now instead of steering it",
  async (ctx: World, text: string) => {
    expect(labels(ctx, text)[0]).toBe("⏩ Send now");
    expect(labels(ctx, text).join(" ")).not.toMatch(/steer/i);
  },
);

/** What the MC does with a send now: the message leaves the queue and is the turn's. */
async function sendNow(ctx: World, text: string) {
  const send = controlsOf(ctx, text).find((part) => part.action === "composer.queue.sendNow")!;
  ctx.host!.dispatch(send.action, send.payload);
  await settle(ctx);
  await updateThread(ctx, (detail) => ({
    ...detail,
    messages: detail.messages.map((m) => {
      if (m.text !== text) return m;
      const { queued: _gone, ...sent } = m as typeof m & { queued?: unknown };
      return sent as typeof m;
    }),
  }));
}

step(
  "the user sends {string} now and then sends {string} now",
  async (ctx: World, a: string, b: string) => {
    await sendNow(ctx, a);
    await sendNow(ctx, b);
  },
);

step(
  "{string} and {string} are each shown once in the conversation and no longer in the queue",
  async (ctx: World, a: string, b: string) => {
    expect(callsTo(ctx, "sendQueuedNow").map((call) => call.args.slice(1))).toEqual([
      [runOf(a), "turn-live"],
      [runOf(b), "turn-live"],
    ]);
    const rows = timeline(ctx).items.flatMap((item) => item.lines.map((l) => shownText(l.text)));
    for (const text of [a, b]) expect(rows.filter((row) => row === text)).toHaveLength(1);
    expect(rows.filter((row) => row.startsWith("⏸ queued"))).toHaveLength(1);
  },
);

step(
  "{string} is still queued and not shown in the conversation",
  async (ctx: World, text: string) => {
    expect(labels(ctx, text)).toContain("⏩ Send now");
  },
);

// --- A message that went back to the queue ------------------------------------------------

step(
  "the user sent {string} now from the queue and it went back to the queue",
  async (ctx: World, text: string) => {
    await queue(ctx, [text], true, false);
    await sendNow(ctx, text);
    expect(
      timeline(ctx)
        .items.flatMap((item) => item.lines)
        .map(isQueuedRow),
    ).not.toContain(true);
    // The steer did not reach the agent, so the MC has the message wait again.
    await updateThread(ctx, (detail) => ({
      ...detail,
      messages: detail.messages.map((m) =>
        m.text === text
          ? ({ ...m, queued: { runId: runOf(text), position: 1, held: false } } as typeof m)
          : m,
      ),
    }));
    expect(labels(ctx, text)).toEqual(["⏩ Send now", "✎ Edit", "✕ Remove"]);
  },
);

step("the user sends {string} now again", async (ctx: World, text: string) => {
  await sendNow(ctx, text);
});

const isQueuedRow = (row: TimelineState["items"][number]["lines"][number]) =>
  shownText(row.text).startsWith("⏸ queued");

step(
  "{string} is shown once in the conversation and no longer in the queue",
  async (ctx: World, text: string) => {
    // Both times the MC was asked for this message and nothing else.
    expect(callsTo(ctx, "sendQueuedNow").map((call) => call.args.slice(1))).toEqual([
      [runOf(text), "turn-live"],
      [runOf(text), "turn-live"],
    ]);
    const rows = timeline(ctx).items.flatMap((item) => item.lines);
    expect(rows.filter((row) => shownText(row.text) === text)).toHaveLength(1);
    expect(rows.filter(isQueuedRow)).toEqual([]);
  },
);

// --- Editing a queued message in place ---------------------------------------------------

/** Saves of an edit the MC has not answered yet, oldest first. */
const pendingSaves = new WeakMap<World, Array<() => void>>();

step("{string} is queued", async (ctx: World, text: string) => {
  await queue(ctx, [text], true, false);
  const releases: Array<() => void> = [];
  pendingSaves.set(ctx, releases);
  ctx.fake!.override("editQueued", () => new Promise<void>((resolve) => releases.push(resolve)));
  // settle() must not wait for the host to go idle while the MC holds a save.
  ctx.held = 1;
});

/** Edit loads the message into the prompt; the text then replaces it and is sent. */
async function editAndSave(ctx: World, from: string, to: string) {
  const edit = controlsOf(ctx, from).find((part) => part.action === "composer.queue.edit")!;
  ctx.host!.dispatch(edit.action, edit.payload);
  await settle(ctx);
  ctx.host!.dispatch("composer.text.set", { text: to });
  ctx.host!.dispatch("composer.submit");
  await settle(ctx);
}

step(
  "the user saved {string} over it and the MC has not answered yet",
  async (ctx: World, text: string) => {
    await editAndSave(ctx, "fix typo", text);
    expect(callsTo(ctx, "editQueued")).toHaveLength(1);
  },
);

step("the user edits it again and saves {string}", async (ctx: World, text: string) => {
  await editAndSave(ctx, "fix typo", text);
});

step(
  "{string} is sent only after the MC answered the first save",
  async (ctx: World, text: string) => {
    expect(callsTo(ctx, "editQueued")).toHaveLength(1);
    pendingSaves.get(ctx)!.shift()!();
    await settle(ctx);
    const saves = callsTo(ctx, "editQueued").map((call) => call.args.slice(1));
    expect(saves).toEqual([
      [runOf("fix typo"), "fix all typos"],
      [runOf("fix typo"), text],
    ]);
  },
);

step("the queued message ends as {string}", async (ctx: World, text: string) => {
  // Answer whatever is still waiting, one save at a time as they are sent.
  for (let round = 0; round < 3; round += 1) {
    for (const release of pendingSaves.get(ctx)!.splice(0)) release();
    await settle(ctx);
  }
  ctx.held = 0;
  await settle(ctx);
  expect(callsTo(ctx, "editQueued").at(-1)!.args[2]).toBe(text);
});

// --- Cancelling an edit ------------------------------------------------------------------

step(
  "the user starts editing the last queued message from the start of the composer",
  async (ctx: World) => {
    ctx.host!.dispatch("composer.queue.edit");
    await settle(ctx);
  },
);

step("the composer holds {string}", async (ctx: World, text: string) => {
  await settle(ctx);
  expect((ctx.host!.state.get("composer") as { text: string }).text).toBe(text);
});

step("the composer holds {string} again", async (ctx: World, text: string) => {
  await settle(ctx);
  expect((ctx.host!.state.get("composer") as { text: string }).text).toBe(text);
});

step("the user cancels the edit", async (ctx: World) => {
  ctx.host!.dispatch("composer.escape");
  await settle(ctx);
});

step("the queued message still reads {string}", async (ctx: World, text: string) => {
  expect(callsTo(ctx, "editQueued")).toHaveLength(0);
  expect(labels(ctx, text)).toContain("✎ Edit");
});

// --- Reaching any queued message from the keyboard ----------------------------------------

const LEADER_KEYS: Record<string, string> = {
  "Send a queued message now": "g",
  "Edit a queued message": "m",
  "Remove a queued message": "d",
};

step(
  "the user chooses {string} by {string} and picks {string} from the list",
  async (ctx: World, entry: string, route: string, text: string) => {
    if (route === "the leader key") {
      await pressKey(ctx, "Ctrl+X");
      await pressKey(ctx, LEADER_KEYS[entry]!);
      await settle(ctx);
    } else {
      await runPaletteCommand(ctx, entry);
    }
    const options = (ctx.host!.state.get("select") as { options: { label: string }[] }).options;
    const label = options.find((option) => option.label.endsWith(text))?.label;
    expect(label, `no "${text}" in the list`).toBeDefined();
    await chooseInPicker(ctx, label!);
  },
);

step(
  "the MC is asked to {string} only the queued run of {string}",
  async (ctx: World, effect: string, text: string) => {
    const method = effect === "send" ? "sendQueuedNow" : "removeQueued";
    expect(callsTo(ctx, method).map((call) => call.args[1])).toEqual([runOf(text)]);
    expect(callsTo(ctx, effect === "send" ? "removeQueued" : "sendQueuedNow")).toHaveLength(0);
  },
);

// --- Send now during a compaction ----------------------------------------------------------

step(
  "the thread is compacting its context and {string} is queued",
  async (ctx: World, text: string) => {
    await updateThread(
      ctx,
      (detail) =>
        ({
          ...detail,
          session: { ...(detail.session as object), status: "running", activeTurnId: "turn-live" },
          messages: [
            ...detail.messages,
            message(`queued-${text}`, "user", text, 5, {
              queued: { runId: runOf(text), position: 1, held: false, compacting: true },
            } as never),
          ],
        }) as unknown as OrchestrationThread,
    );
  },
);

step(
  "the user is offered to skip the compaction and send {string}",
  async (ctx: World, text: string) => {
    expect(labels(ctx, text)[0]).toBe("⏩ Skip compaction and send");
    const send = controlsOf(ctx, text)[0]!;
    expect(send.action).toBe("composer.queue.sendNow");
    ctx.host!.dispatch(send.action, send.payload);
    await settle(ctx);
    // The MC decides how the message goes next; the TUI names the turn it would skip.
    expect(callsTo(ctx, "sendQueuedNow").map((call) => call.args.slice(1))).toEqual([
      [runOf(text), "turn-live"],
    ]);
  },
);
