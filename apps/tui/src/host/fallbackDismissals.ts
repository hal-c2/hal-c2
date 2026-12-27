import type { ModelSelection } from "@hal-c2/contracts";

import type { MutedThreadsStore } from "./mutedThreads.ts";

/** A default out of usage on one machine, and when that usage window resets (null: not said). */
export interface SpentDefault {
  readonly machineId: string;
  readonly model: Pick<ModelSelection, "instanceId" | "model">;
  readonly resetsAt: string | null;
}

export interface FallbackDismissals {
  /** Hides the notice for this default until its window resets. */
  readonly dismiss: (spent: SpentDefault) => void;
  readonly dismissed: (spent: SpentDefault, nowMs: number) => boolean;
  /**
   * Forgets the dismissals of windows with no reset time once their default is in use again
   * (`recovered`): nothing else says that such a window is over.
   */
  readonly settle: (recovered: (key: string) => boolean) => void;
}

/** Two readings of one window's reset are seconds apart; two windows are hours apart. */
const SAME_WINDOW_MS = 60_000;

export const spentDefaultKey = ({ machineId, model }: Omit<SpentDefault, "resetsAt">): string =>
  `${machineId}/${model.instanceId}/${model.model}`;

/**
 * The fallback notices this device dismissed: one entry per default, `<key>@<resetsAt>`, so
 * projects that share a default share its dismissal.
 */
export function createFallbackDismissals(store: MutedThreadsStore): FallbackDismissals {
  // Held in memory too: a file that cannot be written still holds for this run.
  let entries = store.load();
  const change = (edit: (list: ReadonlyArray<string>) => ReadonlyArray<string>) => {
    entries = edit(entries);
    // Another terminal may have dismissed others since.
    store.save(edit(store.load()));
  };
  const parse = (entry: string) => {
    const at = entry.lastIndexOf("@");
    return { key: entry.slice(0, at), resetsAt: entry.slice(at + 1) };
  };
  return {
    dismiss: (spent) => {
      const key = spentDefaultKey(spent);
      change((list) => [
        ...list.filter((entry) => parse(entry).key !== key),
        `${key}@${spent.resetsAt ?? ""}`,
      ]);
    },
    dismissed: (spent, nowMs) => {
      const key = spentDefaultKey(spent);
      const entry = entries.map(parse).find((candidate) => candidate.key === key);
      if (!entry) return false;
      if (entry.resetsAt === "") return spent.resetsAt === null;
      const until = Date.parse(entry.resetsAt);
      return spent.resetsAt === null
        ? nowMs < until
        : Math.abs(Date.parse(spent.resetsAt) - until) < SAME_WINDOW_MS;
    },
    settle: (recovered) => {
      const over = (entry: string) => entry.endsWith("@") && recovered(parse(entry).key);
      if (entries.some(over)) change((list) => list.filter((entry) => !over(entry)));
    },
  };
}
