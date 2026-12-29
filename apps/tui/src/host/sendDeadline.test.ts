// A message the MC does not answer for comes back to its draft, and whatever the MC says
// afterwards, no words are lost and no message is taken twice.
import { afterEach, describe, expect, it } from "bun:test";

import {
  composer,
  openOnThread,
  typeIntoPrompt,
  type ComposerWorld,
} from "../../features/support/steps/composer.steps.ts";
import { pressKey, settle } from "../../features/support/world.ts";
import { SEND_TIMEOUT_MS } from "./sendDeadline.ts";

const worlds: ComposerWorld[] = [];

afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

/** mulberry32: the same orders on every run. */
const random = (seed: number) => () => {
  seed = (seed + 0x6d2b79f5) | 0;
  let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
  t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
  return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
};

interface Call {
  readonly command: string;
  readonly text: string;
  readonly resolve: () => void;
  readonly reject: (error: Error) => void;
}

/** A thread open on an MC that answers when it is told to. */
const world = async () => {
  const ctx = { tags: [], cleanups: [] } as unknown as ComposerWorld;
  worlds.push(ctx);
  const deadlines = new Set<() => void>();
  ctx.later = (ms, run) => {
    if (ms !== SEND_TIMEOUT_MS) return () => {};
    deadlines.add(run);
    return () => deadlines.delete(run);
  };
  await openOnThread(ctx);
  // Sends stay open on purpose.
  ctx.held = 1;
  const calls: Call[] = [];
  /** What the MC took, by command: a repeat of one is answered, not taken again. */
  const taken = new Map<string, string>();
  ctx.fake!.override("sendReply", (...args) => {
    const command = args[7]!.commandId;
    return new Promise<undefined>((resolve, reject) => {
      calls.push({
        command,
        text: args[1],
        resolve: () => {
          if (!taken.has(command)) taken.set(command, args[1]);
          resolve(undefined);
        },
        reject,
      });
    });
  });
  const expire = async () => {
    const [run] = deadlines;
    if (!run) return;
    deadlines.delete(run);
    run();
    await settle(ctx);
  };
  const answer = async (index: number, how: "taken" | "refused") => {
    const [call] = calls.splice(index, 1);
    if (!call) return;
    if (how === "taken") call.resolve();
    // An MC answers a repeat of what it took with that, never with a refusal.
    else if (taken.has(call.command)) call.resolve();
    else call.reject(new Error("refused"));
    await settle(ctx);
  };
  const enter = async () => {
    await pressKey(ctx, "Enter");
    await settle(ctx);
  };
  return { ctx, calls, taken, deadlines, expire, answer, enter };
};

describe("a send the MC does not answer", () => {
  it("goes again as the same command, which the MC takes once", async () => {
    const { ctx, calls, taken, expire, answer, enter } = await world();
    await typeIntoPrompt(ctx, "Run the tests");
    await enter();
    await expire();
    await enter();
    expect(calls).toHaveLength(2);
    expect(calls[1]!.command).toBe(calls[0]!.command);
    await answer(1, "taken");
    expect(composer(ctx).text).toBe("");
    await typeIntoPrompt(ctx, "Run the tests");
    await answer(0, "taken");
    // The late answer is about the first message, not the one being typed.
    expect(composer(ctx).text).toBe("Run the tests");
    expect([...taken.values()]).toEqual(["Run the tests"]);
  });

  it("leaves the draft when the MC says after all that it took it", async () => {
    const { ctx, expire, answer, enter } = await world();
    await typeIntoPrompt(ctx, "Run the tests");
    await enter();
    await expire();
    expect(composer(ctx).notice).toContain("did not answer");
    await typeIntoPrompt(ctx, " and lint");
    await answer(0, "taken");
    expect(composer(ctx).text).toBe("and lint");
    expect(composer(ctx).notice).toBeNull();
  });

  it("goes as a new command once the MC refused the first", async () => {
    const { ctx, calls, expire, answer, enter } = await world();
    await typeIntoPrompt(ctx, "Run the tests");
    await enter();
    const first = calls[0]!.command;
    await expire();
    await answer(0, "refused");
    expect(composer(ctx).text).toBe("Run the tests");
    await enter();
    expect(calls[0]!.command).not.toBe(first);
  });

  for (const seed of [1, 2, 3, 4, 5, 6, 7, 8])
    it(`loses no words and sends nothing twice, in any order (${seed})`, async () => {
      const next = random(seed);
      const { ctx, calls, taken, deadlines, expire, answer, enter } = await world();
      const words: string[] = [];
      const steps: string[] = [];
      for (let i = 0; i < 24; i += 1) {
        const roll = next();
        const pick = Math.floor(next() * calls.length);
        if (roll < 0.2) {
          const word = `word${words.length}`;
          words.push(word);
          steps.push(`type ${word}`);
          await typeIntoPrompt(ctx, ` ${word}`);
        } else if (roll < 0.55) {
          steps.push("enter");
          await enter();
        } else if (roll < 0.75) {
          steps.push("expire");
          await expire();
        } else {
          const how = roll < 0.92 ? "taken" : "refused";
          steps.push(`${how} ${pick}`);
          await answer(pick, how);
        }
        const kept = `${composer(ctx).text} ${[...taken.values()].join(" ")}`.split(/\s+/);
        for (const word of words) expect(kept, steps.join(", ")).toContain(word);
        const messages = [...taken.values()];
        expect(new Set(messages).size, steps.join(", ")).toBe(messages.length);
        expect(composer(ctx).isSendBusy, steps.join(", ")).toBe(deadlines.size > 0);
      }
    });
});
