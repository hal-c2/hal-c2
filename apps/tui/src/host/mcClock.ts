// How far each MC's clock is ahead of this machine's. The MC stamps when a turn began
// with its own clock, so a client that counts from the stamp counts with that clock too:
// a laptop an hour behind would show no work at all, one ahead an hour of it.
import type { ServerConfig } from "@hal-c2/contracts";

import type { TuiClient } from "../connection.ts";
import type { StoreState } from "../store.ts";

/** The MC the client is connected to; other machines go by their id. */
const HOME = "";

export interface McClock {
  /** The home MC's config, asked for at `askedAt`: takes the time it says. */
  readonly home: (config: ServerConfig, askedAt: number) => void;
  /** A store change: a thread opened on another machine asks that machine for its time. */
  readonly follow: (next: Pick<StoreState, "detail" | "shell">) => void;
  /** Now, by the clock of the MC the open thread lives on. */
  readonly nowMs: () => number;
  /** Now, by the clock of the MC the client is connected to: what the thread list counts with. */
  readonly homeNowMs: () => number;
}

export function createMcClock(options: {
  readonly client: Pick<TuiClient, "getServerConfig">;
  /** This machine's clock. */
  readonly nowMs: () => number;
  /** A clock was read: redraw what counts with it. */
  readonly changed: () => void;
}): McClock {
  const ahead = new Map<string, number>();
  const asking = new Set<string>();
  let shown: string | null = null;
  let machine = HOME;

  const read = (of: string, config: ServerConfig, askedAt: number) => {
    const theirs = Date.parse(config.serverTime ?? "");
    if (Number.isNaN(theirs)) return;
    // It said so between the question and the answer, so clocks that agree to within
    // that count as the same: a slow answer is not a clock that is behind.
    const least = theirs - options.nowMs();
    const most = theirs - askedAt;
    const next = Math.max(least, Math.min(0, most));
    if ((ahead.get(of) ?? 0) === next) return void ahead.set(of, next);
    ahead.set(of, next);
    if (of === machine) options.changed();
  };

  return {
    home: (config, askedAt) => read(HOME, config, askedAt),
    follow: ({ detail, shell }) => {
      const row = detail ? shell?.threads.find((thread) => thread.id === detail.id) : undefined;
      const project = shell?.projects.find(({ id }) => id === row?.projectId);
      const id = project?.machineId;
      const key = `${row?.id}\0${id}`;
      if (!row || key === shown) return;
      shown = key;
      machine = id === undefined || id === shell?.machines?.[0]?.id ? HOME : id;
      if (machine === HOME || ahead.has(machine) || asking.has(machine)) return;
      const of = machine;
      const cwd = row.worktreePath ?? project?.workspaceRoot;
      const askedAt = options.nowMs();
      asking.add(of);
      void options.client
        .getServerConfig(cwd)
        .then(
          (config) => read(of, config, askedAt),
          // Asked again when another of its threads opens; until then its clock is ours.
          () => {},
        )
        .finally(() => asking.delete(of));
    },
    nowMs: () => options.nowMs() + (ahead.get(machine) ?? 0),
    homeNowMs: () => options.nowMs() + (ahead.get(HOME) ?? 0),
  };
}
