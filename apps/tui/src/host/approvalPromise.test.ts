// The promise of the approval keys: whatever happened before a press, one that approves does so
// with that very request's command on the screen. Sequences made from a seed, drawn by the real
// renderer; a press is judged by the last frame there was when the answer left.
import { expect, it } from "bun:test";

import { shell, thread as baseThread } from "../../features/support/fakeClient.ts";
import { hostState, openThread, settle } from "../../features/support/threadWorld.ts";
import {
  addItem,
  NOW_MS,
  startRun,
  sync,
  type TurnWorld,
} from "../../features/support/turnWorld.ts";
import { clickText } from "../../features/support/threadWorld.ts";
import { withCleanups } from "../../features/steps.ts";
import { pressKey, resize, snapshot } from "../../features/support/world.ts";
import { ANSWER_GAP_MS } from "./answerGuard.ts";
import { threadKey } from "./sidebarState.ts";

const SEEDS = 6;
const STEPS = 50;
const SIZES = [
  [40, 8],
  [40, 10],
  [40, 12],
  [48, 16],
  [80, 14],
  [80, 24],
  [100, 40],
] as const;
const OPTIONS = {
  usual: undefined,
  "session only": [
    { decision: "acceptForSession", label: "Always" },
    { decision: "cancel", label: "Stop" },
  ],
  "a warning": [
    { decision: "accept", label: "Allow" },
    { decision: "acceptForSession", label: "Always", warning: "It may follow what it reads." },
    { decision: "decline", label: "Deny" },
  ],
} as const;

interface Ask {
  /** Every word of its command begins with it, and no other text on the screen does. */
  readonly mark: string;
  readonly words: number;
  /** The user may have turned to another page of it. */
  turned: boolean;
}
interface Thread {
  readonly id: string;
  readonly fixture: Pick<TurnWorld, "thread" | "turns">;
  readonly asks: Map<string, Ask>;
}

/** Mulberry32: the same numbers from the same seed. */
function numbers(seed: number) {
  let state = seed;
  return (below: number) => {
    state = (state + 0x6d2b79f5) | 0;
    let mixed = Math.imul(state ^ (state >>> 15), 1 | state);
    mixed = (mixed + Math.imul(mixed ^ (mixed >>> 7), 61 | mixed)) ^ mixed;
    return ((((mixed ^ (mixed >>> 14)) >>> 0) / 4294967296) * below) | 0;
  };
}

const word = ({ mark }: Ask, at: number) => `${mark}${at.toString(36)}`;
const commandOf = (ask: Ask) =>
  Array.from({ length: ask.words }, (_, at) => word(ask, at)).join(" ");

async function play(seed: number, tally: { approved: number; held: number }) {
  const next = numbers(seed);
  const pick = <T>(from: ReadonlyArray<T>): T => from[next(from.length)]!;
  const done: string[] = [];
  const ctx = { cleanups: [], columns: 100, rows: 40 } as unknown as TurnWorld;
  const threads: Thread[] = [];
  let current = 0;
  let made = 0;
  let clock = NOW_MS;
  let broken: Error | null = null;
  const open = () => threads[current]!;
  const requests = () => ctx.turns!.requests;

  /** Ends a request, as an answer from any client does. */
  const end = async (id: string) => {
    open().asks.delete(id);
    requests().splice(0, Infinity, ...requests().filter((each) => each.id !== id));
    const items = ctx.turns!.items;
    items.splice(
      0,
      Infinity,
      ...items.filter((each) => each.requestId !== id && each.id !== `call-${id}`),
    );
    await sync(ctx);
  };

  const ask = async (id: string, rowed: boolean, options: keyof typeof OPTIONS) => {
    // The id may be one that waits: then another command takes its place under it.
    if (open().asks.has(id)) await end(id);
    made += 1;
    const asked = {
      mark: `z${made.toString(36).padStart(2, "0")}`,
      words: pick([2, 9, 35, 300]),
      turned: false,
    };
    open().asks.set(id, asked);
    const prompt = commandOf(asked);
    if (rowed)
      await addItem(ctx, "command_execution", {
        id: `call-${id}`,
        status: "running",
        input: prompt,
        output: "",
      });
    await addItem(ctx, "approval_request", {
      id: `ask-${id}`,
      status: "waiting",
      requestId: id,
      requestKind: "command",
      prompt,
      ...(OPTIONS[options] ? { options: OPTIONS[options] } : {}),
    });
  };

  const check = (threadId: string, requestId: string, decision: string) => {
    if (decision === "decline" || decision === "cancel") return;
    const screen = ctx.app!.captureCharFrame();
    const asked = threadId === open().id ? open().asks.get(requestId) : undefined;
    const said = `seed ${seed}: ${decision} for ${requestId} of ${threadId} (${asked?.mark}) after\n  ${done.join("\n  ")}\n${screen}`;
    if (!asked) throw new Error(`No such request waits. ${said}`);
    const shown = (at: number) => new RegExp(`\\b${word(asked, at)}\\b`).test(screen);
    // A page the user turned to has its own part of the command.
    const starts = asked.turned ? screen.includes(asked.mark) : shown(0);
    // All of it, unless the panel says how to read on.
    const whole = shown(asked.words - 1) || asked.turned || screen.includes("… PgDn");
    if (!starts || !whole) throw new Error(`Approved unseen. ${said}`);
    tally.approved += 1;
  };

  const steps: Record<string, () => Promise<unknown>> = {
    asks: async () => {
      const args = [
        pick(["r1", "r2", "r3"]),
        next(3) > 0,
        pick(Object.keys(OPTIONS) as Array<keyof typeof OPTIONS>),
      ] as const;
      done.push(`asks ${args.join(", ")}`);
      await ask(...args);
    },
    "asks again": () => steps.asks!(),
    "asks once more": () => steps.asks!(),
    "asks and it is drawn": async () => {
      await steps.asks!();
      clock += ANSWER_GAP_MS + 1;
      await snapshot(ctx);
    },
    "is answered elsewhere": async () => {
      const [id] = open().asks.keys();
      if (id) await end(id);
    },
    "goes on": () =>
      addItem(ctx, "assistant_message", { text: "And more.\n\n".repeat(1 + next(12)) }),
    "runs commands": async () => {
      for (let count = 1 + next(3); count > 0; count -= 1)
        await addItem(ctx, "command_execution", { input: "ls", output: "ok", exitCode: 0 });
    },
    "a group folds or unfolds": async () => {
      const lines = (
        hostState(ctx, "timeline").items as Array<{
          lines: Array<Record<"action" | "payload" | "right", any>>;
        }>
      ).flatMap((item) => item.lines);
      const fold = lines
        .flatMap((line) => [line, line.right ?? {}])
        .find((part) => part.action === "timeline.workGroup.toggle");
      if (fold) ctx.host!.dispatch(fold.action, fold.payload);
    },
    "another thread": async () => {
      Object.assign(open().fixture, { thread: ctx.thread, turns: ctx.turns });
      current = 1 - current;
      Object.assign(ctx, open().fixture);
      ctx.host!.dispatch("thread.open", { key: threadKey(open().id) });
      await sync(ctx);
    },
    "back again": () => steps["another thread"]!(),
    reconnects: async () => {
      ctx.fake!.emitConnection("reconnecting");
      ctx.fake!.emitConnection("connected");
    },
    resizes: async () => {
      const [columns, rows] = pick(SIZES);
      done.push(`to ${columns}x${rows}`);
      await resize(ctx, columns, rows);
    },
    "resizes before a frame": async () => {
      const [columns, rows] = pick(SIZES);
      ctx.host!.resize({ columns, rows });
      (ctx.app!.setup as unknown as { resize(columns: number, rows: number): void }).resize(
        columns,
        rows,
      );
      Object.assign(ctx, { columns, rows });
    },
    PageUp: () => pressKey(ctx, "PageUp"),
    PageDown: async () => {
      for (const asked of open().asks.values()) asked.turned = true;
      await pressKey(ctx, "PageDown");
    },
    "Ctrl+End": () => pressKey(ctx, "Ctrl+End"),
    Down: () => pressKey(ctx, "Down"),
    Up: () => pressKey(ctx, "Up"),
    "is drawn": () => snapshot(ctx),
    "time passes": async () => {
      clock += ANSWER_GAP_MS + 1;
      await snapshot(ctx);
    },
    approves: async () => {
      const before = tally.approved;
      await pressKey(ctx, pick(["Ctrl+A", "Ctrl+A", "Ctrl+S"]));
      if (open().asks.size > 0 && tally.approved === before) tally.held += 1;
    },
    "approves too": () => steps.approves!(),
    "approves as well": () => steps.approves!(),
    clicks: async () => {
      if (/\[(Approve|Allow)\]/.test(ctx.app!.captureCharFrame()))
        await clickText(ctx, pick(["[Approve]", "[Allow]"])).catch(() => {});
    },
  };

  const run = async () => {
    await openThread(ctx, { ...baseThread(), id: "t1" } as never);
    // The fixtures pin it to one moment; here it runs on.
    Object.defineProperty(ctx, "nowMs", { get: () => clock, set: () => {} });
    await startRun(ctx);
    threads.push({
      id: "t1",
      fixture: { thread: ctx.thread, turns: ctx.turns } as never,
      asks: new Map(),
    });
    const [row] = shell().threads;
    ctx.fake!.emitShell(
      shell([
        { ...row!, id: "t1", title: "One" },
        { ...row!, id: "t2", title: "Two" },
      ] as never),
    );
    const second = { thread: { ...baseThread(), id: "t2", title: "Two" }, turns: undefined };
    threads.push({ id: "t2", fixture: second as never, asks: new Map() });
    await steps["another thread"]!().catch(() => {});
    await startRun(ctx);
    ctx.respond!.approve = async (threadId, requestId, decision) => {
      try {
        check(threadId, requestId, decision);
      } catch (error) {
        broken ??= error as Error;
      }
      await end(requestId);
    };
    for (let at = 0; at < STEPS; at += 1) {
      const name = pick(Object.keys(steps));
      done.push(name);
      await steps[name]!();
      await settle();
      if (broken) throw broken;
    }
    // The keys are not merely silent: with room and a frame, a waiting request is approved.
    for (const id of Array.from(open().asks.keys())) await end(id);
    done.push("the last one");
    // A list the keys opened gives them back.
    ctx.host!.dispatch("composer.focus");
    await resize(ctx, 100, 40);
    await ask("r1", next(2) === 0, "usual");
    clock += ANSWER_GAP_MS + 1;
    for (let frame = 0; frame < 4; frame += 1) await snapshot(ctx);
    const before = tally.approved;
    await pressKey(ctx, "Ctrl+A");
    await settle();
    if (tally.approved !== before + 1)
      throw new Error(
        `seed ${seed}: not approved (${hostState(ctx, "status").text}) after\n  ${done.join("\n  ")}\n${await snapshot(ctx)}`,
      );
  };
  await withCleanups(run, () => ctx.cleanups);
}

it("approves only what the screen shows, whatever came before", async () => {
  const tally = { approved: 0, held: 0 };
  const from = Number(process.env.APPROVAL_SEED ?? 1);
  const count = process.env.APPROVAL_SEED ? Number(process.env.APPROVAL_SEEDS ?? 1) : SEEDS;
  for (let seed = from; seed < from + count; seed += 1) await play(seed, tally);
  if (process.env.APPROVAL_SEED) process.stderr.write(`${JSON.stringify(tally)}\n`);
  // Both ways a press can go were seen, and often.
  if (count > 1) expect(Math.min(tally.approved, tally.held)).toBeGreaterThan(SEEDS);
}, 60_000);
