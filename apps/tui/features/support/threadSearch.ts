// Finding text in the open thread, as `orchestration.searchThread` answers: how often the
// messages of the whole thread have it, and where one of those matches is.
import type { OrchestrationThread } from "@hal-c2/contracts";

import type { TuiClient } from "../../src/connection.ts";
import type { ThreadFindState } from "../../src/host/threadFind.ts";
import { fakeClient, thread as baseThread } from "./fakeClient.ts";
import { hostState, message, openThread, type ThreadWorld } from "./threadWorld.ts";
import { settle, typeText, type World } from "./world.ts";

export interface FindWorld extends ThreadWorld {
  /** What the MC was asked to find in the thread. */
  asked?: unknown[];
  /** The host's waits (typing, counting again), which `pass` ends. */
  waits?: Set<() => void>;
  /** How the scenario searches what it opened, when that is not the thread. */
  search?: (ctx: World, text: string) => Promise<void>;
}

const LINK = /\[([^\]]*)\]\([^)]*\)/g;

/** Counts what the messages say, and steps around the ends, as the MC does. */
const searchMessages =
  (thread: () => OrchestrationThread, asked: unknown[]): TuiClient["searchThread"] =>
  async (input) => {
    asked.push(input);
    const { query, start, offset = 0 } = input;
    const word = query.toLowerCase();
    const entries = thread().messages.map(({ id, turnId, text }) => ({
      id: id as string,
      runId: turnId,
      // A link as it is drawn: its label, not where it leads.
      count: text.replace(LINK, "$1").toLowerCase().split(word).length - 1,
    }));
    const total = entries.reduce((sum, entry) => sum + entry.count, 0);
    let from = 0;
    if (start) {
      const at = entries.findIndex((entry) => entry.id === start.entryId);
      for (const entry of entries.slice(0, at)) from += entry.count;
      from += start.occurrence;
    }
    const activeIndex = total === 0 ? 0 : (((from + offset) % total) + total) % total;
    let occurrence = activeIndex;
    const entry = entries.find(({ count }) => {
      if (occurrence < count) return true;
      occurrence -= count;
      return false;
    });
    return {
      snapshotSequence: 1,
      totalMatches: total,
      activeIndex,
      match: entry ? { entryId: entry.id, runId: entry.runId, occurrence } : null,
    } as never;
  };

/** A thread with these messages, open, on an MC that finds text in it. */
export async function openSearchable(
  ctx: FindWorld,
  messages: ReadonlyArray<ReturnType<typeof message>>,
  options: Parameters<typeof fakeClient>[0] = {},
): Promise<void> {
  ctx.kittyKeyboard = true;
  const waits = (ctx.waits = new Set());
  ctx.hostOptions = {
    ...ctx.hostOptions,
    after: (_ms, run) => {
      waits.add(run);
      return () => waits.delete(run);
    },
  };
  await openThread(ctx, { ...baseThread(), messages } as never, {
    ...options,
    searchThread: searchMessages(() => ctx.thread!, (ctx.asked = [])),
  });
}

/** Lets the host's waits end, and what they start. */
export async function pass(ctx: FindWorld): Promise<void> {
  for (const run of ctx.waits!) {
    ctx.waits!.delete(run);
    run();
  }
  await settle(ctx);
}

export const findBar = (ctx: World) => hostState(ctx, "threadFind") as ThreadFindState | null;

/** Types into the open find bar and waits for its answer. */
export async function findText(ctx: FindWorld, text: string): Promise<void> {
  await typeText(ctx, text);
  await pass(ctx);
}

/** The match marked in the timeline: its text, and how much of its row's text is before it. */
export function markedMatch(ctx: World): { text: string; before: string } | null {
  for (const item of hostState(ctx, "timeline").items) {
    let before = "";
    for (const { text } of item.lines) {
      const parts = text.chunks as Array<{ text: string; bg?: unknown; attributes?: number }>;
      // Underlined on a colour of its own, as a followed quote is.
      const first = parts.findIndex((part) => part.bg && (part.attributes ?? 0) & 8);
      if (first < 0) {
        before += `${parts.map((part) => part.text).join("")}\n`;
        continue;
      }
      const marked = parts.filter((part) => part.bg && (part.attributes ?? 0) & 8);
      before += parts
        .slice(0, first)
        .map((part) => part.text)
        .join("");
      return { text: marked.map((part) => part.text).join(""), before };
    }
  }
  return null;
}
