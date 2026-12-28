// features/providers/pi.feature on the terminal client: what the TUI draws of what the
// MC already sends for Pi (apps/server-ex/lib/hal_c2/pi/thread_runtime.ex), and of Pi's own items.
import { expect } from "bun:test";

import type { ServerProvider } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { THEME } from "../../../src/theme.ts";
import { PROVIDERS } from "../fakeClient.ts";
import {
  findObject,
  pressKey,
  settle as settleWorld,
  snapshot,
  typeText,
  type World,
} from "../world.ts";
import { restartClient, select, type ControlsWorld } from "./controls.steps.ts";
import {
  clickText,
  hostState,
  latestTurn,
  openThread,
  questionRequest,
  recorded,
  settle,
  updateThread,
  type ThreadWorld,
} from "../threadWorld.ts";
import {
  addCommand,
  addItem,
  itemsOf,
  lastOf,
  linesOf,
  settleRun,
  shownItems,
  startRun,
  type TurnWorld,
} from "../turnWorld.ts";
// --- A text edit starts from what is there now (upstream #17206) ----------------------------

// A Pi editor dialog sends the whole current text as the question's initialAnswer, with a
// leading indent and trailing line breaks that must survive the round trip.
const EDITED = "  def run do\n    :value\n  end\n\n";

step(
  "a Pi extension asks the user to edit a text that already has content",
  async (ctx: ThreadWorld) => {
    if (!ctx.app) await openThread(ctx);
    await updateThread(ctx, () => ({
      session: { status: "running" } as never,
      latestTurn: latestTurn("turn-1", 0),
      activities: [
        questionRequest(
          "req-1",
          [
            {
              id: "edit-1",
              header: "Edit it",
              question: "Edit it",
              options: [],
              initialAnswer: EDITED,
            },
          ],
          1,
        ),
      ],
    }));
  },
);

step("the whole text fills the answer composer, ready to edit", async (ctx: ThreadWorld) => {
  expect(hostState(ctx, "mode")).toBe("userInput");
  expect(hostState(ctx, "userInput").customAnswer).toBe(EDITED);
  expect(findObject(ctx, "userInputAnswer").get("text")).toBe(EDITED);
  const screen = await snapshot(ctx);
  expect(screen).toContain("def run do");
});

step(
  "the answer goes back to the extension with its spaces and line breaks as typed",
  async (ctx: ThreadWorld) => {
    await pressKey(ctx, "Enter");
    await settle();
    expect(recorded(ctx, "respondUserInput")).toEqual([["t1", "req-1", { "edit-1": EDITED }]]);
  },
);

// --- Discovered models keep their provider (upstream #16661) --------------------------------

// Pi lists a discovered model under its own provider's name: the slug is "<provider>/<id>" and
// `subProvider` names the provider (apps/server-ex/lib/hal_c2/pi/models.ex).
const piModel = (provider: string, id: string, name: string) => ({
  slug: `${provider}/${id}`,
  name,
  subProvider: provider,
  isCustom: false,
  capabilities: null,
});

step(
  "Pi discovered models from the providers {string} and {string}",
  async (ctx: ControlsWorld, first: string, second: string) => {
    const pi = {
      instanceId: "pi",
      driver: "pi",
      displayName: "Pi",
      enabled: true,
      models: [piModel(first, "gpt-x", "GPT X"), piModel(second, "claude-x", "Claude X")],
    };
    await restartClient(ctx, {
      providers: [...PROVIDERS, pi] as unknown as ReadonlyArray<ServerProvider>,
    });
  },
);

step(
  "the user opens the model picker and searches for {string}",
  async (ctx: World, term: string) => {
    await pressKey(ctx, "Ctrl+Shift+M");
    await settleWorld(ctx);
    expect(select(ctx)).toMatchObject({
      open: true,
      kind: "model",
      status: "ready",
    });
    expect(select(ctx).searchable).toBe(true);
    await typeText(ctx, term);
    await settleWorld(ctx);
  },
);

step("the models from that provider are listed with its name", async (ctx: World) => {
  const { options, query } = select(ctx);
  expect(query).toBe("anthropic");
  expect(options.map(({ label, description }) => [label, description])).toEqual([
    ["Claude X", "Pi · anthropic"],
  ]);
  const screen = await snapshot(ctx);
  expect(screen).toContain("Claude X");
  expect(screen).toContain("Pi · anthropic");
  expect(screen).not.toContain("GPT X");
});

const NOTICE = "pi-notice";

// --- An extension's notification ------------------------------------------------------------------

// The MC writes Pi's `notify` dialog as a notice it marks as an extension's
// (HalC2.Pi.ThreadRuntime), between the turn's tool calls.
step("a Pi extension sends the notification {string}", async (ctx: TurnWorld, text: string) => {
  const message = text.replaceAll("\\n", "\n");
  await startRun(ctx, 60);
  await addCommand(ctx, 1);
  await addItem(ctx, "system_notice", {
    id: NOTICE,
    title: message,
    message,
    origin: "extension",
  });
  await addCommand(ctx, 2);
  await addItem(ctx, "assistant_message", { text: "Done." });
  await settleRun(ctx, "completed", 20);
});

const noticeLines = (ctx: TurnWorld) =>
  shownItems(ctx)
    .filter((item) => item.key === NOTICE)
    .flatMap(linesOf);

step("the thread shows a notice with both lines", async (ctx: TurnWorld) => {
  // In view while the settled turn's work stays folded.
  expect(linesOf(lastOf(ctx, "fold"))[0]!.startsWith("▸ ")).toBe(true);
  expect(itemsOf(ctx, "notice").map((item) => item.key)).toContain(NOTICE);
  expect(noticeLines(ctx)).toEqual(["• Lint finished", "  3 warnings"]);
  const screen = await snapshot(ctx);
  expect(screen).toContain("Lint finished");
  expect(screen).toContain("3 warnings");
});

step("it is not folded into the tool calls", async (ctx: TurnWorld) => {
  // The turn's work, opened: the commands are there, the notice is not among them.
  const fold = linesOf(lastOf(ctx, "fold"))[0]!;
  await clickText(ctx, fold.slice(2));
  // Its group counts the two commands and nothing else, and opened lists only them.
  const summary = itemsOf(ctx, "work").flatMap(linesOf)[0]!;
  expect(summary).toBe("▸ Ran 2 commands");
  await clickText(ctx, summary.slice(2));
  const work = itemsOf(ctx, "work").flatMap(linesOf).join("\n");
  expect(work).toContain("bun test cart-1");
  expect(work).toContain("bun test cart-2");
  expect(work).not.toContain("Lint finished");
  expect(work).not.toMatch(/update/i);
  expect(itemsOf(ctx, "notice").filter((item) => item.key === NOTICE)).toHaveLength(1);
});

step(
  "a Pi extension's {word} notification {string} appears in the thread",
  async (ctx: TurnWorld, tone: string, message: string) => {
    await startRun(ctx, 60);
    await addItem(ctx, "system_notice", {
      id: NOTICE,
      title: message,
      message,
      origin: "extension",
      tone,
    });
  },
);

/** The mark before a notice: its character and the color it is drawn in. */
const MARKS: Record<string, readonly [string, "dim" | "warning"]> = {
  information: ["•", "dim"],
  "a warning, in orange": ["⚠", "warning"],
};

step(/^the notice is marked as (.+)$/, async (ctx: TurnWorld, mark: string) => {
  const [sign, color] = MARKS[mark]!;
  expect(noticeLines(ctx)).toEqual([`${sign} Lint finished`]);
  expect(await snapshot(ctx)).toContain(`${sign} Lint finished`);
  const [first] = shownItems(ctx).find((item) => item.key === NOTICE)!.lines;
  expect(first!.text.chunks[0]!.fg).toEqual(THEME[color]);
});
