// @effect-diagnostics globalDate:off -- Whether a snooze is over is read off the wall clock.
import { OrchestrationV2ShellStreamItem } from "@hal-c2/contracts";
import * as Schema from "effect/Schema";

/** A protocol-3 shell row: `[mc, streamId, kind, row]` ("project" or "thread"). */
export type ShellRow = readonly [string, string, string, Record<string, unknown>];

const decodeItem = Schema.decodeUnknownSync(Schema.toCodecJson(OrchestrationV2ShellStreamItem));

/**
 * One MC's slice of the protocol-3 cluster shell, as the v2 shell stream items the
 * environment shell state already consumes.
 *
 * The cluster shell carries every MC's rows; each environment keeps only its own
 * MC's. Sequences are local to this fold: a snapshot resets them and every later
 * row is numbered after it, which is all the shell reducer compares.
 *
 * A `shell.rows` frame the MC marks `reset` carries all of that MC's rows, so the ones
 * it does not name are gone (the MC restarted with a new epoch, or could not resume
 * this client): the fold removes them, as the desktop's shell store does.
 */
export class ShellShapeFold {
  private sequence = 0;
  private saidLeftOut = "[]";
  // The rows held: project ids, and thread ids with where each thread sits.
  private readonly heldProjects = new Set<string>();
  private readonly heldThreads = new Map<string, "active" | "archive">();
  private readonly mc: string;

  constructor(mc: string) {
    this.mc = mc;
  }

  shell(rows: ReadonlyArray<ShellRow>): ReadonlyArray<OrchestrationV2ShellStreamItem> {
    const projects: Array<unknown> = [];
    const threads: Array<unknown> = [];
    const archivedThreads: Array<unknown> = [];
    this.heldProjects.clear();
    this.heldThreads.clear();
    for (const [mc, id, kind, row] of rows) {
      if (mc !== this.mc) continue;
      if (kind === "project") {
        if (row.deletedAt == null) {
          projects.push(row);
          this.heldProjects.add(id);
        }
      } else if (kind === "thread" && row.deletedAt == null) {
        (row.archivedAt == null ? threads : archivedThreads).push(row);
        this.heldThreads.set(id, row.archivedAt == null ? "active" : "archive");
      }
    }
    this.sequence++;
    this.saidLeftOut = "[]";
    return [
      decodeItem({
        kind: "snapshot",
        snapshot: {
          schemaVersion: 1,
          snapshotSequence: this.sequence,
          projects,
          threads,
          archivedThreads,
        },
      }),
      { kind: "synchronized" },
    ];
  }

  rows(
    mc: string,
    rows: ReadonlyArray<readonly [string, string, Record<string, unknown>]>,
    reset = false,
    /** Threads a reset does not name that may only have been left out of it (`ShellRows.unsure`). */
    unsure: ReadonlySet<string> = new Set(),
  ): ReadonlyArray<OrchestrationV2ShellStreamItem> {
    if (mc !== this.mc) return [];
    const items: Array<OrchestrationV2ShellStreamItem> = [];
    if (reset) {
      const namedProjects = new Set<string>();
      const namedThreads = new Set<string>();
      for (const [id, kind] of rows) (kind === "project" ? namedProjects : namedThreads).add(id);
      // Collected before removing, so the maps are not changed while they are read.
      const goneProjects = [...this.heldProjects].filter((id) => !namedProjects.has(id));
      const goneThreads = [...this.heldThreads].filter(
        ([id]) => !namedThreads.has(id) && !unsure.has(id),
      );
      for (const projectId of goneProjects) {
        this.heldProjects.delete(projectId);
        items.push(decodeItem({ kind: "project.removed", sequence: ++this.sequence, projectId }));
      }
      for (const [threadId, location] of goneThreads) {
        this.heldThreads.delete(threadId);
        items.push(
          decodeItem({ kind: "thread.removed", sequence: ++this.sequence, location, threadId }),
        );
      }
    }
    for (const [id, kind, row] of rows) {
      const sequence = ++this.sequence;
      if (kind === "project") {
        if (row.deletedAt == null) {
          this.heldProjects.add(id);
          items.push(decodeItem({ kind: "project.updated", sequence, project: row }));
        } else {
          this.heldProjects.delete(id);
          items.push(decodeItem({ kind: "project.removed", sequence, projectId: id }));
        }
        continue;
      }
      const location = row.archivedAt == null ? "active" : "archive";
      if (row.deletedAt == null) {
        this.heldThreads.set(id, location);
        items.push(decodeItem({ kind: "thread.updated", sequence, location, thread: row }));
      } else {
        this.heldThreads.delete(id);
        items.push(decodeItem({ kind: "thread.removed", sequence, location, threadId: id }));
      }
    }
    return items;
  }

  /** Says how many settled threads the shell lacks, when that is not what was said last. */
  leftOut(leftOut: ReadonlyArray<SettledLeftOut>): ReadonlyArray<OrchestrationV2ShellStreamItem> {
    const said = JSON.stringify(leftOut);
    if (said === this.saidLeftOut) return [];
    this.saidLeftOut = said;
    return [decodeItem({ kind: "settled.leftOut", sequence: ++this.sequence, leftOut })];
  }
}

/** The settled threads of one project that a limited shell left out. */
export interface SettledLeftOut {
  readonly projectId: string;
  /** Of the threads plugins started, which the MC limits apart from the user's. */
  readonly plugin: boolean;
  readonly count: number;
}

/** What to read of the settled threads left out (`hal-c2.settledThreads`). */
export type SettledAsk =
  | { readonly projectIds: ReadonlyArray<string>; readonly plugin: boolean; readonly limit: number }
  | { readonly query: string }
  | { readonly threadIds: ReadonlyArray<string> };

type Row = Record<string, unknown>;
/** Where a thread sits on its shelf: `[settledAt, id]`. */
type Place = readonly [unknown, string];

/** A shelf the MC left threads out of, read as far as `at` (null: not at all). */
interface Shelf extends SettledLeftOut {
  readonly at: Place | null;
}

const shelfKey = (projectId: unknown, plugin: boolean) => `${String(projectId)}\u0000${plugin}`;
const shelfOf = (row: Row) => shelfKey(row.projectId, row.plugin != null);
/** Whether the MC may leave the thread out (`HalC2.Shell.Settled`), a snooze aside. */
const onShelf = (row: Row) =>
  row.settledOverride === "settled" &&
  row.archivedAt == null &&
  row.deletedAt == null &&
  row.movedTo == null &&
  row.pinnedAt == null &&
  (row.lineage as Row | null | undefined)?.relationshipToParent !== "subagent";
const settledMs = (at: unknown) => (typeof at === "string" ? Date.parse(at) || 0 : 0);
const isOlder = ([at, id]: Place, [otherAt, otherId]: Place) => {
  const apart = settledMs(at) - settledMs(otherAt);
  return apart < 0 || (apart === 0 && id < otherId);
};
/** The oldest of the threads. */
const last = (threads: ReadonlyArray<Place>): Place | null =>
  threads.reduce<Place | null>(
    (oldest, place) => (oldest === null || isOlder(place, oldest) ? place : oldest),
    null,
  );

/**
 * The cluster shell's rows as the client holds them, across the sockets of one
 * client: each MC's rows and the [epoch, rev] they stand at. A shell sub on a new
 * socket sends `have()`, the MC answers with the rows changed since (all of an MC
 * it marks `reset`), and `answer` folds those into what is held, so every session
 * still gets the whole shell. Kept per client, as the thread streams' resume points.
 *
 * Rows sent whole under a settled limit say how many settled threads they leave out, and
 * `leftOut` keeps that count true as those threads are read (`request`, `read`) or change.
 */
export class ShellRows {
  private readonly at = new Map<string, readonly [string, number]>();
  // Per MC, its rows by `kind\0id`.
  private readonly rows = new Map<string, Map<string, ShellRow>>();
  // Per MC that left settled threads out, its shelves by `shelfKey`.
  private readonly shelves = new Map<string, Map<string, Shelf>>();
  // Per MC, the threads held from before its rows were last sent whole, which left them out.
  private readonly unsureOf = new Map<string, Set<string>>();
  // The MC that serves each environment the shell names.
  private readonly mcOf = new Map<string, string>();
  /** Counts the times rows were sent whole: what was asked before then is out of date. */
  generation = 0;

  /** `{mc: [epoch, rev]}` for every MC whose rows are held. */
  have(): Readonly<Record<string, readonly [string, number]>> {
    return Object.fromEntries(this.at);
  }

  /**
   * A `shell` answer: the MCs it lists (reset unless it says otherwise) and the
   * rows the client lacked. MCs it does not list are no longer in the cluster, unless it
   * has rows of theirs: those are held without a place to resume from.
   * Returns every row held.
   */
  answer(
    mcs: ReadonlyArray<Record<string, unknown>>,
    rows: ReadonlyArray<ShellRow>,
  ): ReadonlyArray<ShellRow> {
    const byMc = Map.groupBy(rows, ([mc]) => mc);
    for (const mc of [...this.rows.keys(), ...this.at.keys()]) {
      if (!mcs.some((entry) => String(entry.mc) === mc)) this.forget(mc);
    }
    for (const entry of mcs) {
      const mc = String(entry.mc);
      const own = (byMc.get(mc) ?? []).map(([, id, kind, row]) => [id, kind, row] as const);
      this.changed(mc, own, entry.reset !== false, entry);
      this.serves(mc, entry.environment);
      byMc.delete(mc);
    }
    for (const [mc, own] of byMc) {
      this.changed(
        mc,
        own.map(([, id, kind, row]) => [id, kind, row] as const),
        true,
        {},
      );
    }
    return [...this.rows.values()].flatMap((held) => [...held.values()]);
  }

  /**
   * A `shell.rows` frame, or an MC's part of a `shell` answer: brings that MC's rows to
   * the [epoch, rev] it `told`.
   */
  changed(
    mc: string,
    rows: ReadonlyArray<readonly [string, string, Row]>,
    reset: boolean,
    told: Row,
  ): void {
    if (reset) this.whole(mc, rows, told);
    else for (const [id, kind, row] of rows) this.arrive(mc, id, kind, row);
    if (typeof told.epoch === "string" && typeof told.rev === "number")
      this.at.set(mc, [told.epoch, told.rev]);
  }

  /** An MC removed from the cluster: its rows are no longer part of the shell. */
  forget(mc: string): void {
    this.drop(mc);
    for (const [environmentId, its] of this.mcOf) if (its === mc) this.mcOf.delete(environmentId);
  }

  /** An MC said which environment it serves: its descriptor. */
  serves(mc: string, environment: unknown): void {
    const { environmentId } = (environment ?? {}) as Row;
    if (typeof environmentId === "string") this.mcOf.set(environmentId, mc);
  }

  /** The MC serving `environmentId` and its rows; null while the shell does not name it. */
  peer(
    environmentId: string,
  ): { readonly mc: string; readonly rows: ReadonlyArray<ShellRow> } | null {
    const mc = this.mcOf.get(environmentId);
    return mc === undefined ? null : { mc, rows: [...(this.rows.get(mc)?.values() ?? [])] };
  }

  /** The settled threads of an MC the client does not hold. */
  leftOut(mc: string): ReadonlyArray<SettledLeftOut> {
    return [...(this.shelves.get(mc)?.values() ?? [])].flatMap(({ projectId, plugin, count }) =>
      count > 0 ? [{ projectId, plugin, count }] : [],
    );
  }

  /**
   * Threads held that the MC's rows, sent whole, left out: still settled there, or gone.
   * Reading them by id (`read`) tells which.
   */
  unsure(mc: string): ReadonlySet<string> {
    return this.unsureOf.get(mc) ?? new Set();
  }

  /** The payload that asks an MC for `ask`; null when it left none of that out. */
  request(mc: string, ask: SettledAsk): Row | null {
    if ("query" in ask && this.leftOut(mc).length === 0) return null;
    if (!("projectIds" in ask)) return { ...ask };
    const shelves = ask.projectIds.flatMap((projectId) => {
      const shelf = this.shelves.get(mc)?.get(shelfKey(projectId, ask.plugin));
      return shelf && shelf.count > 0
        ? [[projectId, ask.plugin, shelf.at?.[0] ?? null, shelf.at?.[1] ?? null]]
        : [];
    });
    return shelves.length === 0 ? null : { shelves, limit: ask.limit };
  }

  /** Takes in the MC's answer to `request`. Returns the rows that changes for the client. */
  read(mc: string, ask: SettledAsk, answer: Row): ReadonlyArray<readonly [string, string, Row]> {
    const rows = answer.rows as ReadonlyArray<ShellRow>;
    const unsure = this.unsureOf.get(mc);
    // A row held is as new as the answer, or newer: its changes come on their own.
    const news = rows.flatMap(([, id, kind, row]) =>
      this.held(mc).has(`${kind}\u0000${id}`) && !unsure?.has(id) ? [] : [[id, kind, row] as const],
    );
    for (const [id, kind, row] of news) this.arrive(mc, id, kind, row);
    if ("threadIds" in ask) {
      for (const id of ask.threadIds) {
        if (!unsure?.delete(id)) continue;
        const gone = { ...this.held(mc).get(`thread\u0000${id}`)![3], deletedAt: "gone" };
        // It was not among those the MC counted.
        this.count(mc, gone, 1);
        this.held(mc).set(`thread\u0000${id}`, [mc, id, "thread", gone]);
        news.push([id, "thread", gone]);
      }
    }
    if ("projectIds" in ask) {
      for (const projectId of ask.projectIds) {
        const key = shelfKey(projectId, ask.plugin);
        const shelf = this.shelves.get(mc)?.get(key);
        if (!shelf) continue;
        const places = (threads: ReadonlyArray<ShellRow>) =>
          threads.flatMap(([, id, , row]): Place[] =>
            onShelf(row) && shelfOf(row) === key ? [[row.settledAt, id]] : [],
          );
        const at = last(places(rows)) ?? shelf.at;
        // Some past it are held already: opened by a link, found by a search, or woken.
        const past = places(
          [...this.held(mc).values()].filter(
            ([, , , row]) => !(Date.parse(String(row.snoozedUntil)) > Date.now()),
          ),
        ).filter((place) => at === null || isOlder(place, at));
        const left = (ask.plugin ? answer.settledPluginLeftOut : answer.settledLeftOut) as Row;
        const count = Math.max(0, Number(left[projectId] ?? 0) - past.length);
        this.shelves.get(mc)!.set(key, { ...shelf, at, count });
      }
    }
    return news;
  }

  private drop(mc: string): void {
    for (const kept of [this.rows, this.at, this.shelves, this.unsureOf]) kept.delete(mc);
  }

  /** An MC's rows sent whole: those it does not name are gone, unless it left them out. */
  private whole(mc: string, rows: ReadonlyArray<readonly [string, string, Row]>, told: Row): void {
    const before = this.rows.get(mc);
    this.drop(mc);
    this.generation++;
    for (const [id, kind, row] of rows)
      this.held(mc).set(`${kind}\u0000${id}`, [mc, id, kind, row]);
    if (told.settledLeftOut === undefined) return;
    // Pinned and snoozed threads are sent from anywhere on the shelf: they are no place on it.
    const sent = Map.groupBy(
      rows.filter(([, , row]) => onShelf(row) && row.snoozedUntil == null),
      ([, , row]) => shelfOf(row),
    );
    const shelves = new Map<string, Shelf>();
    for (const [left, plugin] of [
      [told.settledLeftOut, false],
      [told.settledPluginLeftOut, true],
    ] as const) {
      for (const [projectId, count] of Object.entries((left ?? {}) as Record<string, number>)) {
        const key = shelfKey(projectId, plugin);
        const at = last((sent.get(key) ?? []).map(([id, , row]) => [row.settledAt, id]));
        shelves.set(key, { projectId, plugin, count, at });
      }
    }
    this.shelves.set(mc, shelves);
    const unsure = new Set<string>();
    for (const [key, held] of before ?? []) {
      const [, id, kind, row] = held;
      if (kind !== "thread" || !onShelf(row) || this.held(mc).has(key)) continue;
      if (!shelves.has(shelfOf(row))) continue;
      this.held(mc).set(key, held);
      this.count(mc, row, -1);
      unsure.add(id);
    }
    this.unsureOf.set(mc, unsure);
  }

  /** One row of an MC's; a settled thread it had left out is one fewer. */
  private arrive(mc: string, id: string, kind: string, row: Row): void {
    const held = this.held(mc);
    const key = `${kind}\u0000${id}`;
    if (kind === "thread" && !this.unsureOf.get(mc)?.delete(id) && !held.has(key)) {
      const shelf = this.shelves.get(mc)?.get(shelfOf(row));
      // One settled since is newer than the threads left out; a new one was never settled.
      const wasLeftOut =
        row.settledOverride === "settled"
          ? shelf?.at == null || isOlder([row.settledAt, id], shelf.at)
          : row.unsettledAt != null;
      if (wasLeftOut) this.count(mc, row, -1);
    }
    held.set(key, [mc, id, kind, row]);
  }

  private count(mc: string, row: Row, by: number): void {
    const shelf = this.shelves.get(mc)?.get(shelfOf(row));
    if (shelf)
      this.shelves.get(mc)!.set(shelfOf(row), { ...shelf, count: Math.max(0, shelf.count + by) });
  }

  private held(mc: string): Map<string, ShellRow> {
    let held = this.rows.get(mc);
    if (held === undefined) this.rows.set(mc, (held = new Map()));
    return held;
  }
}
